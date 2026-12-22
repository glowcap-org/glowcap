//! One writer. Each call borrows authority for that observation only.
#[cfg(test)]
use super::run::Run;
use super::run::{Caller, once};
use super::*;
use rooms_application::server::operations::operator::deployment::{Action, MAX_VIEW, Request};
use rooms_platform::storage;
use std::{
	fs,
	os::unix::{
		fs::PermissionsExt,
		net::{UnixDatagram, UnixListener},
	},
	time::SystemTime,
};

pub(super) struct Controller {
	path: PathBuf,
	socket: UnixDatagram,
	receipts: std::collections::VecDeque<Value>,
}
impl Controller {
	fn remember(&mut self, revision: &str, node: &str, result: &Value) {
		const CAPACITY: usize = 8;
		self.receipts.truncate(CAPACITY - 1);
		self.receipts.push_front(
			json!({"request":revision,"node":node,"verified":result["converged"]==true,"reason":result["failure"]}),
		);
	}
	pub fn publish(&self, report: &mut Value) -> Result<()> {
		report["receipts"] = json!(self.receipts);
		self.write_view(report)
	}
	fn write_view(&self, report: &mut Value) -> Result<()> {
		report["updated"] = json!(u64::try_from(
			SystemTime::now().duration_since(SystemTime::UNIX_EPOCH)?.as_millis()
		)?);
		let mut bytes = serde_json::to_vec(report)?;
		if bytes.len() > MAX_VIEW {
			*report = json!({
				"revision":report["revision"], "updated":report["updated"],
				"active":report["active"], "receipts":report["receipts"],
				"target":null, "conditions":{}, "offers":{},
				"summary":"This plan is too large for the operator page. Review and apply it on the host."
			});
			bytes = serde_json::to_vec(report)?;
		}
		// The view is a disposable projection. Publish an entire snapshot
		// under the private console parent before a reader can open it.
		let dir = self.path.parent().ok_or("no report directory")?;
		let (tmp, mut file) = storage::atomic::staged(dir, "status")?;
		let mut save = || -> std::io::Result<()> {
			use std::io::Write;
			file.write_all(&bytes)?;
			file.set_permissions(fs::Permissions::from_mode(0o644))?;
			fs::rename(&tmp, &self.path)
		};

		if let Err(error) = save() {
			let _ = fs::remove_file(tmp);
			return Err(error.into());
		}
		Ok(())
	}
	fn receive(&self) -> std::io::Result<Option<Request>> {
		let mut buffer = [0; 1025];
		let n = self.socket.recv(&mut buffer)?;
		Ok(std::str::from_utf8(&buffer[..n]).ok().and_then(Request::parse))
	}
	pub fn boundary(&self, revision: &str) -> Result<()> {
		for _ in 0..32 {
			match self.receive() {
				Ok(Some(req)) if req.revision == revision && req.work == Action::Withdraw => {
					return Err("approval withdrawn".into());
				}
				Ok(_) => {}
				Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => return Ok(()),
				Err(e) => return Err(e.into()),
			}
		}
		Err("operator queue is busy. Review the latest plan".into())
	}
	async fn host(&self, root: &Path, maintenance: Option<&Path>, request: HostRequest) -> Result<Value> {
		let requested = request.maintenance.as_deref();
		if let (Some(held), Some(path)) = (maintenance, requested)
			&& held != path
		{
			return Ok(json!({"ok":false,"summary":"Maintenance lock differs from the running controller."}));
		}
		let maintenance = maintenance.or(requested);
		let caller = match &request.action {
			HostAction::Reset { confirm } => Caller::Reset(confirm.as_deref()),
			HostAction::Plan { apply, node } => Caller::Host {
				apply: *apply,
				node: node.as_deref(),
			},
			HostAction::Register(registration) => {
				let result = lock(root, maintenance).and_then(|_locks| registration.commit(root));
				return Ok(result.unwrap_or_else(|error| json!({"ok":false,"summary":error.to_string()})));
			}
		};
		Ok(once(maintenance, root, self, caller).await?.0)
	}
	fn pause(&self, resetting: bool) -> Result<()> {
		let mut notice = json!({
			"revision":operation()?, "target":null, "conditions":{}, "offers":{},
			"active":null,
			"summary":"The host is updating this deployment. Repairs are paused until the next check."
		});
		// A replacement directory must not inherit the previous epoch's receipts.
		if resetting {
			self.write_view(&mut notice)
		} else {
			self.publish(&mut notice)
		}
	}
	async fn serve_host(
		&mut self,
		root: &Path,
		maintenance: Option<&Path>,
		stream: std::os::unix::net::UnixStream,
		grants: &mut Vec<admission::Listener>,
	) -> Result<()> {
		let Ok((stream, request)) = transport::accept(stream) else {
			return Ok(());
		};
		let resetting = matches!(&request.action, HostAction::Reset { confirm: Some(_) });
		if request.action.mutates() {
			self.pause(resetting)?;
		}
		let response = self.host(root, maintenance, request).await?;
		if resetting && (response["reset"] == true || reset::pending(root).try_exists()?) {
			// A refused confirmation leaves the current epoch intact.
			grants.clear();
			self.receipts.clear();
		}
		transport::reply(stream, &response);
		Ok(())
	}
	async fn cycle(
		&mut self,
		root: &Path,
		maintenance: Option<&Path>,
		listener: &UnixListener,
		grants: &mut Vec<admission::Listener>,
	) -> Result<()> {
		let (mut report, mut offer) =
			match transport::scan(listener, once(maintenance, root, self, Caller::Observe)).await? {
				transport::Scan::Complete(plan) => plan,
				transport::Scan::Host(stream) => return self.serve_host(root, maintenance, stream, grants).await,
			};
		self.publish(&mut report)?;
		admission::refresh(&root.join("console"), grants, std::mem::take(&mut offer.grants));
		let deadline = std::time::Instant::now() + Duration::from_secs(60);
		loop {
			match transport::wait(root, &self.socket, listener, grants, deadline)? {
				transport::Wake::Refresh => return Ok(()),
				transport::Wake::Host => return self.serve_host(root, maintenance, listener.accept()?.0, grants).await,
				transport::Wake::Admission(index) => {
					let listener = &grants[index];
					let Ok((stream, bot)) = listener.accept() else { continue };
					let Ok(seat) = listener.grant.seat(&bot) else {
						transport::reply(
							stream,
							&json!({"ok":false,"summary":"Admission unavailable. Check the grant."}),
						);
						continue;
					};
					self.pause(false)?;
					let (result, _) = once(
						maintenance,
						root,
						self,
						Caller::Admission {
							grant: &listener.grant,
							seat: &seat,
						},
					)
					.await?;
					transport::reply(stream, &admission::receipt(&result));
				}
				transport::Wake::Operator => {
					let Some(req) = self.receive()? else { continue };
					if !req.allowed(&report) {
						continue;
					}
					let Action::Approve { node } = req.work else { continue };
					let (mut result, _) = once(
						maintenance,
						root,
						self,
						Caller::Operator {
							before: &offer,
							node: &node,
						},
					)
					.await?;
					self.remember(&req.revision, &node, &result);
					// A full refresh may wait on unrelated resources.
					self.publish(&mut result)?;
				}
			}
			return Ok(());
		}
	}
}
pub(super) async fn run(root: &Path, maintenance: Option<&Path>, local: Option<HostRequest>) -> Result<Value> {
	let console = root.join("console");
	let view = console.join("view");
	for dir in [&console, &view] {
		if dir.is_symlink() {
			return Err("linked console directories are not supported".into());
		}
		storage::create_directory(dir)?;
	}
	let lock = fs::File::open(&console)?;
	match lock.try_lock() {
		Ok(()) => {}
		Err(std::fs::TryLockError::WouldBlock) => {
			return transport::submit(&console, &local.ok_or("deployment controller already running")?);
		}
		Err(e) => return Err(e.into()),
	}
	fs::set_permissions(&console, fs::Permissions::from_mode(0o700))?;
	fs::set_permissions(&view, fs::Permissions::from_mode(0o711))?;
	let (listener, socket) = transport::bind(&console)?;

	let mut controller = Controller {
		path: view.join("status.json"),
		socket,
		receipts: Default::default(),
	};
	if let Some(request) = local {
		// No watcher will replace a stale offer after a one-shot mutation.
		if request.action.mutates() {
			transport::retire_view(root)?;
		}
		return controller.host(root, maintenance, request).await;
	}
	let mut grants = vec![];
	eprintln!("Watching baseline.json. Operators may approve changes to saved targets.");
	let mut delay = 1;
	loop {
		match controller.cycle(root, maintenance, &listener, &mut grants).await {
			Ok(()) => delay = 1,
			Err(error) => {
				grants.clear();
				eprintln!("Controller unavailable. Retrying in {delay}s. {error}");
				tokio::time::sleep(Duration::from_secs(delay)).await;
				delay = (delay * 2).min(30);
			}
		}
	}
}

#[cfg(test)]
impl Controller {
	pub(super) fn fixture(path: PathBuf, socket: UnixDatagram) -> Self {
		Self {
			path,
			socket,
			receipts: Default::default(),
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn reset_failure_and_status_agree_on_the_next_host_action() -> Result<()> {
		let root = std::env::temp_dir().join(operation()?);
		fs::create_dir_all(root.join("console/view"))?;
		let controller = Controller::fixture(root.join("console/view/status.json"), UnixDatagram::unbound()?);
		fs::write(reset::pending(&root), "{}")?;
		for message in [reset::INTERRUPTED, reset::REBUILD] {
			let mut run = Run::new(&controller, Caller::Reset(Some("confirmed")))?;
			run.report.block(&Step::Deployment, "Host operation failed".into());
			let (reply, _) = run.finish(&root)?;
			assert_eq!(reply["summary"], message);
			assert_eq!(transport::control(&root, None)?["summary"], message);
			assert_eq!(reply["failure"], "Host operation failed");
			assert_eq!(reply["converged"], false);
			if message == reset::INTERRUPTED {
				fs::rename(reset::pending(&root), reset::rebuilding(&root))?;
			}
		}
		fs::remove_dir_all(root)?;
		Ok(())
	}
	#[test]
	fn withdrawal_is_scoped_to_the_current_approval() -> Result<()> {
		let (socket, sender) = UnixDatagram::pair()?;
		socket.set_nonblocking(true)?;
		let controller = Controller::fixture(PathBuf::new(), socket);
		let revision = operation()?;
		let withdraw = |id: &str| {
			sender.send(
				json!({"revision":id,"work":{"action":"withdraw"}})
					.to_string()
					.as_bytes(),
			)
		};
		withdraw(&operation()?)?;
		controller.boundary(&revision)?;
		withdraw(&revision)?;
		assert!(controller.boundary(&revision).is_err());
		controller.boundary(&operation()?)?;
		Ok(())
	}
	#[test]
	fn an_uncertain_seat_never_owns_the_next_operator_plan() -> Result<()> {
		let root = std::env::temp_dir().join(operation()?);
		fs::create_dir(&root)?;
		let mut controller = Controller::fixture(root.join("status.json"), UnixDatagram::unbound()?);
		let cfg: Baseline = serde_json::from_value(
			json!({"owner":"pat","rooms":[{"name":"work","policy":"private","admit":["desk"]}],"bots":{"desk":{"state":"running","harness":"claude","permission":"safe"}}}),
		)?;
		let grant = admission::declarations(&cfg, &cfg.generation()?).pop().unwrap();
		let seat = grant.seat("desk")?;
		let mut admission = Run::new(
			&controller,
			Caller::Admission {
				grant: &grant,
				seat: &seat,
			},
		)?;
		admission.report.fail(
			true,
			&Step::Seat("desk".into(), "work".into()),
			&Fault::from(std::io::Error::other("/host/path refused")),
			"Check the seat.",
		);
		admission.report.fail(
			false,
			&Step::Room("work".into()),
			&Fault::from("no confirmed seat in work"),
			"Check the room.",
		);
		admission.report.fail(
			false,
			&Step::Agent("desk".into()),
			&Fault::from(format!("expected a private directory at {}", root.display())),
			"Check the bot.",
		);
		let (failed, _) = admission.finish(&root)?;
		assert!(!failed.to_string().contains(root.to_str().unwrap()));
		assert_eq!(failed["conditions"]["seat/desk/work"]["status"], "unknown");
		// Only a sentence this module wrote reaches the page, whatever the other error says.
		assert!(!failed.to_string().contains("/host/path"));
		assert!(failed.to_string().contains("no confirmed seat in work"));
		let mut next = Run::new(&controller, Caller::Observe)?;
		next.target(&root, &cfg, cfg.schedule(Scope::All)?.dependencies)?;
		next.observe(&Step::Owner, Observation::new(Some("session".into()), vec![]));
		let policy = Observation::new(
			Some("room".into()),
			vec![Change::Policy {
				from: "open".into(),
				to: "private".into(),
			}],
		);
		next.observe(&Step::Room("work".into()), policy.clone());
		let (mut report, offer) = next.finish(&root)?;
		let req = Request {
			revision: report["revision"].as_str().unwrap().into(),
			work: Action::Approve {
				node: "room/work".into(),
			},
		};
		assert!(req.allowed(&report));

		// The directory can withdraw only the run it actually sees. Even
		// the compact view must carry the selected row and review identity.
		controller.socket.set_nonblocking(true)?;
		let mut applying = Run::new(
			&controller,
			Caller::Operator {
				before: &offer,
				node: "room/work",
			},
		)?;
		applying.observe(&Step::Room("work".into()), policy);
		applying.before(&Step::Room("work".into()))?;
		let mut active: Value = serde_json::from_slice(&fs::read(&controller.path)?)?;
		let withdraw = Request {
			revision: active["revision"].as_str().unwrap().into(),
			work: Action::Withdraw,
		};
		assert!(withdraw.allowed(&active));
		assert!(!withdraw.allowed(&report));
		assert!(!req.allowed(&active));
		active["summary"] = json!("x".repeat(MAX_VIEW));
		controller.publish(&mut active)?;
		assert!(withdraw.allowed(&active));
		assert_eq!(active["active"], json!({"request":req.revision,"node":"room/work"}));

		for i in 0..10 {
			controller.remember(&i.to_string(), "room/work", &json!({"converged":true}));
		}
		let mut pause = json!({"target":null,"active":null});
		controller.publish(&mut pause)?;
		assert_eq!(pause["receipts"][0]["request"], "9");
		report["summary"] = json!("x".repeat(MAX_VIEW));
		controller.publish(&mut report)?;
		assert!(!req.allowed(&report));
		assert_eq!(report["receipts"].as_array().unwrap().len(), 8);
		assert_eq!(report["receipts"][7]["request"], "2");
		assert!(fs::metadata(&controller.path)?.len() < MAX_VIEW as u64);
		fs::remove_dir_all(root)?;
		Ok(())
	}
}
