//! One writer. Each call borrows authority for that observation only.
mod admission;
mod report;
mod retirement;
mod run;
mod transport;

use super::{CommandLine, HostAction, HostRequest, Result, baseline, host, live, operation};
use super::{
	Infrastructure,
	provider::{Provider, Reset},
};
use baseline::{Baseline, Scope, Step, schedule};
use host::reset;
use live::{Change, Observation};
use rooms_application::server::operations::operator::deployment::{
	Action, MAX_REQUEST, MAX_VIEW, REVIEW_FORMAT, Request, is_review,
};
use rooms_platform::storage;
#[cfg(test)]
use run::Run;
use run::{Caller, once};
use serde_json::{Value, json};
use std::{
	fs,
	os::unix::{
		fs::PermissionsExt,
		net::{UnixDatagram, UnixListener},
	},
	path::{Path, PathBuf},
	time::Duration,
	time::SystemTime,
};

/// Why a run its operator withdrew stopped.
const WITHDRAWN: &str = "Approval withdrawn. No further changes will start";

struct Controller {
	provider: Infrastructure,
	path: PathBuf,
	socket: UnixDatagram,
	receipts: std::collections::VecDeque<Value>,
}
impl Controller {
	/// The receipt covers one approval. Only a full survey can attest to
	/// the rest of the deployment, which may take time to observe again.
	fn publish_repair(&mut self, revision: &str, node: &str, mut result: Value) -> Result<()> {
		const CAPACITY: usize = 8;
		if !is_review(&result) {
			return Err("Only an operator review can produce a receipt.".into());
		}
		let verified = result["converged"] == true;
		// A step can fail on its own before the withdrawal is read.
		let withdrawn = result["failure"]
			.as_str()
			.is_some_and(|said| said.starts_with(WITHDRAWN));
		self.receipts.truncate(CAPACITY - 1);
		self.receipts.push_front(
			json!({"request":revision,"node":node,"verified":verified,"withdrawn":withdrawn,"reason":result["failure"]}),
		);
		if verified {
			result["converged"] = json!(false);
			result["summary"] = json!("Verified the requested changes. Checking the rest of the deployment.");
		}
		self.publish(&mut result)
	}
	pub fn publish(&self, report: &mut Value) -> Result<()> {
		report["receipts"] = json!(self.receipts);
		self.write_view(report)
	}
	fn write_view(&self, report: &mut Value) -> Result<()> {
		if !is_review(report) {
			return Err("Only an operator review can be published.".into());
		}
		report["updated"] = json!(u64::try_from(
			SystemTime::now().duration_since(SystemTime::UNIX_EPOCH)?.as_millis()
		)?);
		let mut bytes = serde_json::to_vec(report)?;
		if bytes.len() > MAX_VIEW {
			*report = json!({
				"format": REVIEW_FORMAT, "revision":report["revision"], "updated":report["updated"],
				"ok":report["ok"], "converged":report["converged"],
				"active":report["active"], "receipts":report["receipts"],
				"target":null, "conditions":{}, "offers":{},
				"summary":"This report is too large for the Deployment page. The host administrator can read it with configure."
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
		let mut buffer = [0; MAX_REQUEST + 1];
		let n = self.socket.recv(&mut buffer)?;
		Ok(std::str::from_utf8(&buffer[..n]).ok().and_then(Request::parse))
	}
	pub fn boundary(&self, revision: &str) -> Result<()> {
		for _ in 0..32 {
			match self.receive() {
				Ok(Some(req)) if req.revision == revision && matches!(req.work, Action::Withdraw {}) => {
					return Err(WITHDRAWN.into());
				}
				Ok(_) => {}
				Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => return Ok(()),
				Err(e) => return Err(e.into()),
			}
		}
		Err("The operator queue is busy".into())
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
			HostAction::Management { name, adopt, confirm } => {
				let result = host::Managed::change(&self.provider, root, maintenance, name, *adopt, confirm.as_deref());
				return Ok(result.unwrap_or_else(|error| json!({"ok":false,"summary":error.to_string()})));
			}
			HostAction::Remove { name, confirm, release } => {
				let result =
					retirement::run(&self.provider, root, maintenance, name, confirm.as_deref(), *release).await;
				return Ok(result.unwrap_or_else(|error| json!({"ok":false,"summary":error.to_string()})));
			}
			HostAction::Reset { confirm } => Caller::Reset(confirm.as_deref()),
			HostAction::Plan {
				confirm,
				expected,
				apply,
				node,
				detail,
			} => Caller::Host {
				confirm: confirm.as_deref(),
				expected: expected.as_deref(),
				detail: *detail,
				apply: *apply,
				node: node.as_deref(),
			},
			HostAction::Register(registration) => {
				let result = host::lock(root, maintenance).and_then(|_locks| registration.commit(root));
				return Ok(result.unwrap_or_else(|error| json!({"ok":false,"summary":error.to_string()})));
			}
		};
		Ok(once(maintenance, root, self, caller).await?.0)
	}
	fn pause(&self, resetting: bool) -> Result<()> {
		let mut notice = json!({
			"format": REVIEW_FORMAT, "revision":operation()?, "ok":true, "converged":false,
			"target":null, "conditions":{}, "offers":{},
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
					let (result, _) = once(
						maintenance,
						root,
						self,
						Caller::Operator {
							before: &offer,
							node: &node,
						},
					)
					.await?;
					self.publish_repair(&req.revision, &node, result)?;
				}
			}
			return Ok(());
		}
	}
}
pub(crate) async fn run(root: &Path, command: CommandLine<'_>) -> Result<Value> {
	match command {
		CommandLine::Admit(bot) => admission::request(root, bot),
		CommandLine::Status => transport::control(root, None),
		CommandLine::Request(input) => transport::control(root, Some(input)),
		CommandLine::Watch { maintenance } => serve(root, maintenance, None).await,
		CommandLine::Host(request) => serve(root, None, Some(request)).await,
	}
}

async fn serve(root: &Path, maintenance: Option<&Path>, local: Option<HostRequest>) -> Result<Value> {
	let console = root.join("console");
	let view = console.join("view");
	for dir in [&console, &view] {
		if dir.is_symlink() {
			return Err("linked console directories are not supported".into());
		}
		storage::create_directory(dir)?;
	}
	let _guard = match storage::LocalLock::try_acquire(fs::File::open(&console)?) {
		Ok(guard) => guard,
		Err(std::fs::TryLockError::WouldBlock) => {
			return transport::submit(&console, &local.ok_or("deployment controller already running")?);
		}
		Err(e) => return Err(e.into()),
	};
	fs::set_permissions(&console, fs::Permissions::from_mode(0o700))?;
	fs::set_permissions(&view, fs::Permissions::from_mode(0o711))?;
	let (listener, socket) = transport::bind(&console)?;

	let mut controller = Controller::new(view.join("status.json"), socket);
	if let Some(request) = local {
		// No watcher will replace a stale offer after a one-shot mutation.
		if request.action.mutates() {
			host::retire_view(root)?;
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

impl Controller {
	fn new(path: PathBuf, socket: UnixDatagram) -> Self {
		Self {
			path,
			socket,
			receipts: Default::default(),
			provider: Infrastructure::default(),
		}
	}
}

#[cfg(test)]
mod tests;
