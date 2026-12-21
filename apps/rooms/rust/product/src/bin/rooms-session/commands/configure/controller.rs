//! A plan revision is a short-lived, single-use offer. After interruption
//! always observe again. A queued repair never survives its controller.
use super::*;
use crate::reconcile::State;
use execution::Execution;
use rooms_application::server::operations::operator::deployment::{Action, MAX_VIEW, Request};
use rooms_platform::storage;
use std::{fs, path::PathBuf};
pub(super) fn load(source: &Path) -> Result<Baseline> {
	let cfg: Baseline = serde_json::from_slice(
		&storage::read(&source.join("baseline.json"), 1024 * 1024)?.ok_or("missing baseline.json")?,
	)?;
	cfg.validate()?;
	Ok(cfg)
}
pub(super) fn select(mut cfg: Baseline, node: Option<&str>) -> Result<Baseline> {
	let Some(node) = node else { return Ok(cfg) };
	cfg.retire.clear();
	if node == "bots" {
		cfg.rooms.retain(|r| !r.members.empty());
	} else if let Some(bot) = node.strip_prefix("bot/") {
		if !cfg.bots.contains_key(bot) {
			return Err("unknown bot".into());
		}
		cfg.bots.retain(|n, _| n == bot);
		cfg.rename.retain(|r| r.to == bot);
		cfg.rooms.retain(|r| r.members.includes(bot));
		for r in &mut cfg.rooms {
			r.members = profile::Members::Named(vec![bot.to_owned()]);
		}
	} else {
		cfg.bots.clear();
		cfg.rename.clear();
		if node == "owner" {
			cfg.rooms.clear()
		} else if node != "rooms" {
			let name = node
				.strip_prefix("room/")
				.ok_or("select owner, rooms, bots, room/NAME or bot/NAME")?;
			cfg.rooms.retain(|r| r.name == name);
			if cfg.rooms.is_empty() {
				return Err("unknown room".into());
			}
		}
		for r in &mut cfg.rooms {
			r.members = Default::default();
		}
	}
	Ok(cfg)
}
fn includes(node: &str, step: &Value) -> bool {
	let Some(target) = step["target"].as_str() else {
		return false;
	};
	match node {
		"rooms" => target.starts_with("room/"),
		"bots" => target.starts_with("bot/"),
		"owner" => target == node,
		_ => (node.starts_with("room/") || node.starts_with("bot/")) && target == node,
	}
}
pub(super) struct Publication {
	path: PathBuf,
	pub revision: String,
	reviewed: Option<Value>,
	failure: Option<String>,
	pub execution: Execution,
	binary: [u8; 32],
	version: String,
}
impl Publication {
	pub(super) fn inputs(&mut self, root: &Path, cfg: &Baseline) -> Result<inputs::Inputs> {
		let inputs = inputs::Inputs::capture(root, cfg, &self.binary)?;
		if self.reviewed.is_some() && self.version != inputs.version {
			return Err("deployment inputs changed since review".into());
		}
		self.version = inputs.version.clone();
		Ok(inputs)
	}
	pub(super) fn reviewed(&self, node: &str, events: &[Value]) -> bool {
		let Some(previous) = self.reviewed.as_ref() else {
			return true;
		};
		reviewed(previous, node, events)
	}
	pub(super) fn publish(&self, report: &mut Value, accepting: bool) -> Result<()> {
		if let Some(reason) = &self.failure {
			report["failure"] = json!(reason);
		}
		let journal = &self.execution.journal;
		report["execution"] = json!(journal.current);
		report["history"] = json!(journal.history);
		report["resumable"] = json!(accepting && journal.resumable(&self.version));
		report["revision"] = json!(self.revision);
		report["accepting"] = json!(accepting);
		report["updated"] = json!(execution::now()?);
		let bytes = serde_json::to_vec(report)?;
		if bytes.len() > MAX_VIEW {
			return Err("deployment view exceeds limit".into());
		}
		// The view is a disposable projection. Publish an entire snapshot
		// under the private console parent before a reader can open it.
		let dir = self.path.parent().ok_or("no report directory")?;
		let (tmp, mut file) = storage::atomic::staged(dir, "status")?;
		let mut save = || -> std::io::Result<()> {
			use std::io::Write;
			file.write_all(&bytes)?;
			#[cfg(unix)]
			{
				use std::os::unix::fs::PermissionsExt;
				file.set_permissions(fs::Permissions::from_mode(0o644))?;
			}
			fs::rename(&tmp, &self.path)
		};

		if let Err(error) = save() {
			let _ = fs::remove_file(tmp);
			return Err(error.into());
		}
		Ok(())
	}
}
#[cfg(not(unix))]
pub(super) async fn watch(_: &Options) -> Result<Value> {
	Err("the controller requires a Unix host".into())
}
#[cfg(unix)]
pub(super) async fn watch(options: &Options) -> Result<Value> {
	if ["apply", "baseline", "node", "json", "request", "status"]
		.iter()
		.any(|k| options.get(k).is_some())
	{
		return Err("use --watch with --dir alone".into());
	}
	let root = &options.state;
	let console = root.join("console");
	let view = console.join("view");
	use std::os::unix::fs::{FileTypeExt, PermissionsExt};
	for dir in [&console, &view] {
		if dir.is_symlink() {
			return Err("linked console directories are not supported".into());
		}
		storage::create_directory(dir)?;
	}
	let lock = fs::File::open(&console)?;
	lock.try_lock().map_err(|_| "deployment controller already running")?;
	// Only the inner directory is mounted. Docker runs with all capabilities
	// dropped. It can traverse the view without access to the host's parent.
	fs::set_permissions(&console, fs::Permissions::from_mode(0o700))?;
	fs::set_permissions(&view, fs::Permissions::from_mode(0o711))?;
	let endpoint = view.join("request.sock");
	if let Ok(meta) = endpoint.symlink_metadata() {
		if !meta.file_type().is_socket() {
			return Err("unexpected file at the deployment socket".into());
		}
		fs::remove_file(&endpoint)?;
	}
	let socket = std::os::unix::net::UnixDatagram::bind(&endpoint)?;
	socket.set_nonblocking(true)?;
	fs::set_permissions(&endpoint, fs::Permissions::from_mode(0o622))?;
	let mut publication = Publication {
		path: view.join("status.json"),
		revision: String::new(),
		reviewed: None,
		failure: None,
		execution: Execution::open(console.join("repairs.json"), socket)?,
		binary: inputs::implementation()?,
		version: String::new(),
	};
	eprintln!("Watching baseline.json. Operators may request checks and repairs of saved targets.");
	loop {
		publication.revision = super::super::operation().map_err(|_| "cannot allocate revision")?;
		let node = publication
			.execution
			.journal
			.current
			.as_ref()
			.filter(|_| publication.execution.running())
			.map(|run| run.node.clone());
		let result = once(
			options,
			root,
			root,
			node.is_some(),
			node.as_deref(),
			Some(&mut publication),
		)
		.await?;
		if node.is_some() {
			publication.reviewed = None;
			let outcome = result["steps"].as_array().and_then(|steps| {
				steps
					.iter()
					.find(|s| matches!(s["status"].as_str(), Some("unconfirmed" | "blocked" | "drift")))
			});
			publication.failure = outcome.and_then(|step| step["message"].as_str()).map(str::to_owned);
			if publication.execution.running() {
				publication.execution.update(|j, t| {
					j.stop(
						if result["converged"] == true {
							State::Verified
						} else {
							State::Blocked
						},
						t,
					)
				})?;
			}
			continue;
		}
		let exec = &mut publication.execution;
		let deadline = std::time::Instant::now() + Duration::from_secs(60);
		let mut buffer = [0; 1025];
		while wait(root, &exec.socket, deadline)? {
			let size = exec.socket.recv(&mut buffer)?;
			let Some(req) = std::str::from_utf8(&buffer[..size]).ok().and_then(Request::parse) else {
				continue;
			};
			if req.revision != publication.revision {
				continue;
			}
			let waiting = exec.journal.current.as_ref().is_some_and(|run| run.state.waiting());
			match req.work {
				Action::Check => break,
				Action::Cancel if waiting => {
					exec.update(|j, t| j.stop(State::Cancelled, t))?;
					publication.failure = None;
					break;
				}
				Action::Resume if result["resumable"] == true => {
					exec.update(|j, t| j.resume(req.revision, &publication.version, t))?;
				}
				Action::Repair { node }
					if !waiting
						&& result["accepting"] == true
						&& result["steps"].as_array().is_some_and(|steps| {
							steps.iter().any(|s| s["status"] == "planned" && includes(&node, s))
						}) =>
				{
					exec.update(|j, t| j.start(req.revision, node, publication.version.clone(), t))?;
				}
				_ => continue,
			}
			publication.failure = None;
			publication.reviewed = Some(result);
			break;
		}
	}
}

#[cfg(unix)]
fn wait(root: &Path, socket: &std::os::unix::net::UnixDatagram, deadline: std::time::Instant) -> Result<bool> {
	use nix::poll::{PollFd, PollFlags, PollTimeout, poll};
	use std::os::fd::AsFd;
	// The controller is idle here. All session runtimes have been closed.
	#[cfg(target_os = "linux")]
	let events = {
		use nix::sys::inotify::{AddWatchFlags as Flags, InitFlags, Inotify};
		Inotify::init(InitFlags::IN_NONBLOCK | InitFlags::IN_CLOEXEC)
			.ok()
			.filter(|events| {
				events
					.add_watch(root, Flags::IN_CLOSE_WRITE | Flags::IN_MOVED_TO | Flags::IN_DELETE)
					.is_ok()
			})
	};
	let socket_fd = PollFd::new(socket.as_fd(), PollFlags::POLLIN);
	#[cfg(not(target_os = "linux"))]
	let mut fds = {
		let _ = root;
		[socket_fd]
	};
	#[cfg(target_os = "linux")]
	let mut fds = vec![socket_fd];
	#[cfg(target_os = "linux")]
	if let Some(watch) = &events {
		fds.push(PollFd::new(watch.as_fd(), PollFlags::POLLIN));
	}
	loop {
		let left = deadline.saturating_duration_since(std::time::Instant::now());
		if left.is_zero() || poll(&mut fds, PollTimeout::try_from(left)?)? == 0 {
			return Ok(false);
		}
		#[cfg(target_os = "linux")]
		if let Some(watch) = &events
			&& fds[1].any() == Some(true)
			&& watch
				.read_events()?
				.iter()
				.any(|event| event.name.as_deref() == Some(std::ffi::OsStr::new("baseline.json")))
		{
			return Ok(false);
		}
		if fds[0].any() == Some(true) {
			return Ok(true);
		}
	}
}

fn reviewed(previous: &Value, node: &str, events: &[Value]) -> bool {
	let Some(before) = previous["steps"].as_array() else {
		return false;
	};
	// Never silently pull a changed prerequisite into a scoped repair.
	events
		.iter()
		.filter(|e| e["status"] == "planned")
		.all(|e| includes(node, e) && before.contains(e))
}

#[cfg(test)]
mod tests {
	use super::*;
	#[test]
	fn a_repair_cannot_expand_into_new_work_after_review() {
		let step = json!({"target":"room/desk","status":"planned","message":"restore private policy"});
		let previous = json!({"steps":[step]});
		let allows = |node: &str, events: &[Value]| reviewed(&previous, node, events);
		assert!(allows("room/desk", std::slice::from_ref(&step)));
		assert!(!allows("bot/desk", std::slice::from_ref(&step)));
		assert!(allows("rooms", std::slice::from_ref(&step)));
		assert!(!allows("bots", std::slice::from_ref(&step)));
		let unseen = json!({"target":"room/office","status":"planned"});
		assert!(!allows("rooms", &[unseen]));
		let extra = json!({"target":"owner","status":"planned","message":"grant operator"});
		assert!(!allows("room/desk", &[step, extra]));
	}
}
