//! A plan revision is a short-lived, single-use offer. After interruption
//! always observe again. A queued repair never survives its controller.
use super::*;
use crate::reconcile::State;
use execution::{Execution, Scope};
use rooms_application::server::operations::operator::deployment::{Action, MAX_VIEW, Request};
use rooms_platform::storage;
use std::{fs, path::PathBuf};
enum Caller<'a> {
	Host,
	Operator,
	Admission(&'a admission::Grant),
}
pub(super) struct Controller {
	path: PathBuf,
	pub revision: String,
	reviewed: Option<Value>,
	failure: Option<String>,
	pub execution: Execution,
	binary: [u8; 32],
	version: String,
	private: bool,
	pub(super) grants: Vec<admission::Grant>,
}
impl Controller {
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
		intent::reviewed(previous, node, events)
	}
	pub(super) fn tracks_progress(&self, phase: Phase, status: &str) -> bool {
		// The UI needs a fresh boundary before an effect and a final snapshot.
		// Avoid serializing the growing plan once per proposed change.
		!self.private
			&& (matches!(status, "checking" | "reconciling" | "blocked" | "unconfirmed")
				|| phase == Phase::Verify && status == "current")
	}
	pub(super) fn publish(&self, report: &mut Value, accepting: bool) -> Result<()> {
		if self.private {
			return Ok(());
		}
		self.publish_view(report, accepting)
	}
	fn publish_view(&self, report: &mut Value, accepting: bool) -> Result<()> {
		if !self.private
			&& let Some(reason) = &self.failure
			&& !self.execution.host_owned()
		{
			report["failure"] = json!(reason);
		}
		let journal = &self.execution.journal;
		report["execution"] = json!(journal.current);
		report["history"] = json!(journal.history);
		let running = self.execution.running();
		let waiting = journal.current.as_ref().is_some_and(|r| r.state.waiting());
		report["pause"] = json!(!self.private && running && !self.execution.host_owned());
		report["cancel"] = json!(!self.private && (running || waiting) && !self.execution.host_owned());
		report["repair"] = json!(accepting && !waiting && !running);
		if accepting
			&& !self.execution.host_owned()
			&& journal.resumable(&self.version)
			&& let Some(run) = &journal.current
			&& let Scope::Operator(node) = &run.node
		{
			let steps = report["steps"].as_array().ok_or("missing plan")?;
			let selected: Vec<_> = steps
				.iter()
				.enumerate()
				.filter_map(|(i, step)| (step["status"] == "planned" && intent::includes(node, step)).then_some(i))
				.collect();
			report["resume"] = json!(selected);
		}
		for item in report["history"].as_array_mut().into_iter().flatten() {
			redact(item);
		}
		redact(&mut report["execution"]);
		report["revision"] = json!(self.revision);
		report["accepting"] = json!(accepting);
		report["updated"] = json!(execution::now()?);
		let mut bytes = serde_json::to_vec(report)?;
		if bytes.len() > MAX_VIEW {
			// A large plan must not take down the host controller. Never offer
			// approval of work that the operator cannot see in full.
			report["target"] = Value::Null;
			report["dependencies"] = Value::Null;
			report["steps"] = json!([]);
			report["history"] = json!([]);
			if let Some(view) = report.as_object_mut() {
				view.remove("resume");
			}
			report["repair"] = json!(false);
			report["summary"] = json!("This plan is too large for the operator page. Review and apply it on the host.");
			bytes = serde_json::to_vec(report)?;
			if bytes.len() > MAX_VIEW {
				return Err("deployment status exceeds limit".into());
			}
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
fn redact(run: &mut Value) {
	if run["node"].is_object() {
		run["node"] = json!("deployment");
		run["pending"] = Value::Null;
		run["completed"] = json!([]);
	}
}
impl Controller {
	// A privileged host apply can include prerequisites and retirements.
	// Its scope is never selectable through the operator socket.
	pub(super) fn begin(&mut self, plan: &Plan) -> Result<()> {
		if !self.private {
			if !self.execution.running() || self.execution.host_owned() {
				return Err("no approved repair".into());
			}
			return Ok(());
		}
		let scope = Scope::Host {
			node: plan.node.clone(),
			source: plan.source.clone(),
		};
		let version = self.version.clone();
		let request = self.revision.clone();
		self.execution.update(|j, t| {
			if let Some(run) = &j.current
				&& run.state.waiting()
			{
				if !matches!(run.node, Scope::Host { .. }) {
					return Err("resume or cancel the pending operator repair first");
				}
				if run.node == scope && j.resumable(&version) {
					return j.resume(request, &version, t);
				}
				j.stop(State::Cancelled, t)?;
			}
			j.start(request, scope, version, t)
		})?;
		self.host_status("The host is applying a repair.", false)
	}
	async fn host(&mut self, root: &Path, maintenance: Option<&Path>, request: HostRequest) -> Result<Value> {
		match request {
			HostRequest::Plan(plan) => self.execute(root, maintenance, plan, Caller::Host).await,
			HostRequest::Register {
				registration,
				maintenance: requested,
			} => {
				let result = lock(root, maintenance, requested.as_deref()).and_then(|_locks| registration.commit(root));
				Ok(result.unwrap_or_else(|error| json!({"ok":false,"summary":error.to_string()})))
			}
		}
	}
	async fn execute(
		&mut self,
		root: &Path,
		maintenance: Option<&Path>,
		plan: Plan,
		caller: Caller<'_>,
	) -> Result<Value> {
		let private = !matches!(caller, Caller::Operator);
		let grant = if let Caller::Admission(grant) = caller {
			Some(grant)
		} else {
			None
		};
		self.grants.clear();
		self.private = private;
		self.revision = operation()?;
		if private && plan.apply {
			self.host_status("The host is checking the deployment.", false)?;
		}
		let mut result = once(maintenance, root, &plan, self, grant).await?;
		self.reviewed = None;
		if plan.apply {
			if self.execution.running() {
				let state = if result["converged"] == true {
					State::Verified
				} else {
					State::Blocked
				};
				self.execution.update(|j, t| j.stop(state, t))?;
			}
			if !private {
				self.failure = result["steps"]
					.as_array()
					.and_then(|steps| {
						steps
							.iter()
							.find(|s| matches!(s["status"].as_str(), Some("unconfirmed" | "blocked" | "drift")))
					})
					.and_then(|step| step["message"].as_str())
					.map(str::to_owned);
			}
		}
		if private {
			if plan.apply {
				let ok = result["converged"] == true;
				self.host_status(
					if ok {
						"Host repair verified."
					} else {
						"Host repair incomplete. Check the result on the host."
					},
					ok,
				)?;
			}
			result["execution"] = json!(self.execution.journal.current);
			result["history"] = json!(self.execution.journal.history);
			if plan.source.is_none() {
				result["admissionDirectories"] = admission::paths(root, &self.grants)?;
			}
		}
		Ok(result)
	}
	// Never publish a host command's paths, alternate baseline or diagnostics.
	fn host_status(&self, summary: &str, ok: bool) -> Result<()> {
		self.publish_view(
			&mut json!({"target":null,"summary":summary,"steps":[],"ok":ok,"converged":ok}),
			false,
		)
	}
	fn accept(&mut self, req: Request, result: &Value) -> Result<bool> {
		if !req.allowed(result) {
			return Ok(false);
		}
		let exec = &mut self.execution;

		match req.work {
			Action::Check => return Ok(true),
			Action::Cancel => {
				exec.update(|j, t| j.stop(State::Cancelled, t))?;
				self.failure = None;
				return Ok(true);
			}
			Action::Resume => {
				exec.update(|j, t| j.resume(req.revision, &self.version, t))?;
			}
			Action::Repair { node }
				if result["steps"].as_array().is_some_and(|steps| {
					steps
						.iter()
						.any(|s| s["status"] == "planned" && intent::includes(&node, s))
				}) =>
			{
				exec.update(|j, t| j.start(req.revision, Scope::Operator(node), self.version.clone(), t))?;
			}
			_ => return Ok(false),
		}
		self.failure = None;
		self.reviewed = Some(result.clone());
		Ok(true)
	}
}
pub(super) async fn run(root: &Path, maintenance: Option<&Path>, local: Option<HostRequest>) -> Result<Value> {
	use std::os::unix::fs::PermissionsExt;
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
		revision: String::new(),
		reviewed: None,
		failure: None,
		execution: Execution::open(console.join("repairs.json"), socket)?,
		binary: inputs::implementation()?,
		version: String::new(),
		private: false,
		grants: vec![],
	};
	if let Some(request) = local {
		return controller.host(root, maintenance, request).await;
	}
	let mut grants = Vec::new();
	eprintln!("Watching baseline.json. Operators may request checks and repairs of saved targets.");
	loop {
		let node = controller
			.execution
			.journal
			.current
			.as_ref()
			.filter(|r| r.state == State::Running)
			.and_then(|r| match &r.node {
				Scope::Operator(node) => Some(node.clone()),
				Scope::Host { .. } => None,
			});
		let applying = node.is_some();
		let result = controller
			.execute(
				root,
				maintenance,
				Plan {
					source: None,
					maintenance: None,
					apply: applying,
					node,
				},
				Caller::Operator,
			)
			.await?;
		if applying {
			continue;
		}
		let declared = if result["accepting"] == true {
			std::mem::take(&mut controller.grants)
		} else {
			vec![]
		};
		admission::refresh(&console, &mut grants, declared);
		let deadline = std::time::Instant::now() + Duration::from_secs(60);
		loop {
			match transport::wait(root, &controller.execution.socket, &listener, &grants, deadline)? {
				transport::Wake::Refresh => break,
				transport::Wake::Admission(index) => {
					let listener = &grants[index];
					let Ok((stream, bot)) = listener.accept() else { continue };
					let plan = listener.grant.plan(&bot);
					if let Ok(plan) = plan
						&& !controller
							.execution
							.journal
							.current
							.as_ref()
							.is_some_and(|run| run.state.waiting())
					{
						let response = controller
							.execute(root, maintenance, plan, Caller::Admission(&listener.grant))
							.await?;
						transport::reply(stream, &admission::receipt(&response));
					} else {
						transport::reply(
							stream,
							&json!({"ok":false,"summary":"Admission unavailable. Check the grant and active repair."}),
						);
						continue;
					}
					break;
				}
				transport::Wake::Host => {
					let Ok((stream, request)) = transport::accept(&listener) else {
						continue;
					};
					let response = controller.host(root, maintenance, request).await?;
					transport::reply(stream, &response);
					break;
				}
				transport::Wake::Operator => {
					let mut buffer = [0; 1025];
					let size = controller.execution.socket.recv(&mut buffer)?;
					let Some(req) = std::str::from_utf8(&buffer[..size]).ok().and_then(Request::parse) else {
						continue;
					};
					if controller.accept(req, &result)? {
						break;
					}
				}
			}
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	fn fixture(root: &Path) -> Controller {
		let socket = std::os::unix::net::UnixDatagram::unbound().unwrap();
		socket.set_nonblocking(true).unwrap();
		Controller {
			path: root.join("status.json"),
			revision: "a".repeat(32),
			reviewed: None,
			failure: None,
			execution: Execution::open(root.join("repairs.json"), socket).unwrap(),
			binary: [0; 32],
			version: "test".into(),
			private: true,
			grants: vec![],
		}
	}
	#[test]
	fn oversized_plan_is_never_offered_for_approval() -> Result<()> {
		let root = std::env::temp_dir().join(operation()?);
		fs::create_dir(&root)?;
		let mut controller = fixture(&root);
		controller.private = false;
		let mut view = json!({"steps":[{"message":"a".repeat(MAX_VIEW)}],"resume":[0]});
		controller.publish(&mut view, true)?;
		assert!(view.get("resume").is_none());
		assert_eq!(view["repair"], false);
		assert!(view["target"].is_null());
		assert_eq!(view["accepting"], true);
		assert!(fs::metadata(&controller.path)?.len() < MAX_VIEW as u64);
		fs::remove_dir_all(root)?;
		Ok(())
	}
	#[test]
	fn uncertainty_survives_a_later_success_and_never_prints_a_link() {
		let mut controller = fixture(&std::env::temp_dir().join(operation().unwrap()));
		let mut report = Run::new(&mut controller);
		let cause = std::io::Error::other("bad ocapn://secret");
		report.fail(Phase::Apply, "room/a", &cause, "Check the session.");
		report.record(Phase::Verify, "room/a", vec![]);
		let value = report.finish(true).unwrap();
		assert_eq!(value["steps"][0]["status"], "unconfirmed");
		assert_eq!(value["converged"], false);
		assert!(!value.to_string().contains("secret"));
	}

	#[test]
	fn host_and_operator_share_one_history_but_cannot_resume_each_others_work() -> Result<()> {
		let root = std::env::temp_dir().join(operation()?);
		fs::create_dir(&root)?;
		let mut controller = fixture(&root);
		let plan = Plan {
			source: Some(root.join("private-profile")),
			node: None,
			maintenance: None,
			apply: true,
		};
		controller.begin(&plan)?;
		controller
			.execution
			.boundary(&controller.revision, Some("retire/private-bot"))?;
		drop(controller);
		let mut controller = fixture(&root);
		controller.private = false;
		let mut view = json!({"steps":[]});
		controller.publish(&mut view, true)?;
		assert_eq!(view["execution"]["state"], "interrupted");
		assert_eq!(view["execution"]["node"], "deployment");
		assert!(!view.to_string().contains("private"));
		for work in [
			Action::Resume,
			Action::Cancel,
			Action::Pause,
			Action::Repair { node: "rooms".into() },
		] {
			assert!(!controller.accept(
				Request {
					revision: controller.revision.clone(),
					work
				},
				&view
			)?);
		}
		controller.private = true;
		controller.revision = operation()?;
		controller.begin(&plan)?;
		assert_eq!(
			controller.execution.journal.current.as_ref().unwrap().id,
			"a".repeat(32)
		);
		controller.execution.update(|j, t| j.stop(State::Verified, t))?;
		controller.private = false;
		let mut view =
			json!({"steps":[{"target":"bot/desk","status":"planned"},{"target":"room/desk","status":"planned"}]});
		controller.publish(&mut view, true)?;
		assert!(controller.accept(
			Request {
				revision: controller.revision.clone(),
				work: Action::Repair { node: "rooms".into() }
			},
			&view
		)?);
		controller.execution.update(|j, t| j.stop(State::Paused, t))?;
		controller.private = true;
		assert!(controller.begin(&plan).is_err());
		controller.private = false;
		let mut next = json!({"steps":view["steps"]});
		controller.publish(&mut next, true)?;
		assert_eq!(next["resume"], json!([1]));
		assert!(!next.to_string().contains("private"));
		fs::remove_dir_all(root)?;
		Ok(())
	}
}
