//! A plan revision is a short-lived, single-use offer. After interruption
//! always observe again. A queued repair never survives its controller.
use super::*;
use rooms_application::server::operations::operator::deployment::{Action, MAX_VIEW, Request};
use rooms_platform::storage;
use std::{fs, path::PathBuf, time::SystemTime};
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
	revision: String,
	reviewed: Option<Value>,
	last: Option<Value>,
}
impl Publication {
	pub(super) fn check(&self, target: &Value) -> Result<()> {
		if self.reviewed.as_ref().is_some_and(|old| old["target"] != *target) {
			return Err("target changed since review".into());
		}
		Ok(())
	}
	pub(super) fn reviewed(&self, node: &str, events: &[Value]) -> bool {
		let Some(previous) = self.reviewed.as_ref() else {
			return true;
		};
		let Some(before) = previous["steps"].as_array() else {
			return false;
		};
		// Never silently pull a changed prerequisite into a scoped repair.
		events
			.iter()
			.filter(|e| e["status"] == "planned")
			.all(|e| includes(node, e) && before.contains(e))
	}
	pub(super) fn publish(&self, report: &mut Value, accepting: bool) -> Result<()> {
		if let Some(last) = &self.last {
			report["last"] = last.clone();
		}
		report["revision"] = json!(self.revision);
		report["accepting"] = json!(accepting);
		report["updated"] = json!(SystemTime::now().duration_since(SystemTime::UNIX_EPOCH)?.as_millis());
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
	if ["apply", "baseline", "node", "json"]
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
	let socket = tokio::net::UnixDatagram::bind(&endpoint)?;
	fs::set_permissions(&endpoint, fs::Permissions::from_mode(0o622))?;
	let mut work = None;
	let mut reviewed = None;
	let mut last = None;
	eprintln!("Watching baseline.json. Operators may request checks and repairs of saved targets.");
	loop {
		let publication = Publication {
			path: view.join("status.json"),
			revision: super::super::operation().map_err(|_| "cannot allocate revision")?,
			reviewed: reviewed.take(),
			last: last.clone(),
		};
		let node: Option<String> = work.take();
		let request = publication.reviewed.as_ref().map(|r| r["revision"].clone());
		let result = once(options, root, root, node.is_some(), node.as_deref(), Some(publication)).await?;
		if let Some(node) = node {
			let outcome = result["steps"].as_array().and_then(|steps| {
				steps
					.iter()
					.find(|s| matches!(s["status"].as_str(), Some("unconfirmed" | "blocked" | "drift")))
			});
			last = Some(
				json!({"request":request,"node":node,"updated":result["updated"],"ok":result["ok"],"message":outcome.map_or(&result["summary"],|s|&s["message"])}),
			);
			continue;
		}
		let deadline = tokio::time::Instant::now() + Duration::from_secs(60);
		let mut buffer = [0; 1025];
		while let Ok(received) = tokio::time::timeout_at(deadline, socket.recv(&mut buffer)).await {
			let input = std::str::from_utf8(&buffer[..received?]).ok();
			if let Some(action) = input.and_then(Request::parse)
				&& result["revision"] == action.revision
				&& result["accepting"] == true
			{
				let Action::Repair { node } = action.work else { break };
				if result["steps"]
					.as_array()
					.is_some_and(|steps| steps.iter().any(|s| s["status"] == "planned" && includes(&node, s)))
				{
					work = Some(node);
					reviewed = Some(result.clone());
					break;
				}
			}
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	#[test]
	fn a_repair_cannot_expand_into_new_work_after_review() {
		let step = json!({"target":"room/desk","status":"planned","message":"restore private policy"});
		let previous = Publication {
			path: PathBuf::new(),
			revision: String::new(),
			reviewed: Some(json!({"steps":[step]})),
			last: None,
		};
		assert!(previous.reviewed("room/desk", std::slice::from_ref(&step)));
		assert!(!previous.reviewed("bot/desk", std::slice::from_ref(&step)));
		assert!(previous.reviewed("rooms", std::slice::from_ref(&step)));
		assert!(!previous.reviewed("bots", std::slice::from_ref(&step)));
		let unseen = json!({"target":"room/office","status":"planned"});
		assert!(!previous.reviewed("rooms", &[unseen]));
		let extra = json!({"target":"owner","status":"planned","message":"grant operator"});
		assert!(!previous.reviewed("room/desk", &[step, extra]));
	}
}
