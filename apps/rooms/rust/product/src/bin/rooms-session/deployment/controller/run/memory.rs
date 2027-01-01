//! Run a real stop plan with adversarial changes between survey, apply and
//! verification. Operations outside this scenario fail instead of touching a host.
use super::*;
use crate::deployment::provider::*;
use crate::deployment::{baseline::profile::Bot, host::Writer};
use std::{cell::RefCell, os::unix::net::UnixDatagram, path::PathBuf, sync::Arc};

#[derive(Clone, Default)]
struct Memory {
	running: RefCell<Running>,
	cached: bool,
	busy: std::cell::Cell<bool>,
	lose_reply: bool,
	stops: RefCell<Vec<String>>,
	removed: std::cell::Cell<bool>,
}
impl Provider for Memory {}
impl Workloads for Memory {
	async fn snapshot(&self, _: &Path) -> Result<Self> {
		Ok(Self {
			cached: true,
			..self.clone()
		})
	}
	fn cached(&self) -> bool {
		self.cached
	}
	async fn running(&self, _: &Path, key: &str) -> Result<Running> {
		assert_eq!(key, "desk");
		Ok(self.running.borrow().clone())
	}
	async fn status(&self, id: &AgentId) -> Result<Value> {
		assert_eq!(self.running.borrow().agent.as_ref(), Some(id));
		Ok(json!({"running":true,"status":{"sending":0,"open_turns":0,"queued":u32::from(self.busy.get())}}))
	}
	async fn stop_agent(&self, _: &Writer<'_>, _: &AgentId) -> Result<()> {
		unreachable!()
	}
	async fn stop(&self, _: &Writer<'_>, key: &str, reviewed: &Running) -> Result<()> {
		assert!(!self.cached && !reviewed.empty() && *self.running.borrow() == *reviewed);
		self.stops.borrow_mut().push(key.into());
		self.running.replace(Running::default());
		if self.lose_reply {
			return Err("lost stop reply".into());
		}
		Ok(())
	}
	async fn base(&self, _: &Path) -> Result<(SessionId, DirectoryId)> {
		unreachable!()
	}
	async fn session(&self, _: &Path, _: &str) -> Result<Option<SessionId>> {
		unreachable!()
	}
	async fn agent(&self, _: &Path, _: &str) -> Result<Option<AgentId>> {
		unreachable!()
	}
	fn project(&self, _: &Path, _: &str) -> Result<Option<String>> {
		unreachable!()
	}
	fn workdir(&self, _: &Bot) -> String {
		unreachable!()
	}
	async fn initialize(&self, _: &Writer<'_>, _: &str) -> Result<()> {
		unreachable!()
	}
	async fn start_session(&self, _: &Writer<'_>, _: &str) -> Result<()> {
		unreachable!()
	}
	async fn start_agent(&self, _: &Writer<'_>, _: &str) -> Result<()> {
		unreachable!()
	}
}
impl Connections for Memory {
	fn transport(&self) -> glowcap::RuntimeConfig {
		glowcap::RuntimeConfig::providers([])
	}
	async fn workspace(&self, _: &SessionId) -> Result<String> {
		unreachable!()
	}
	async fn locator(&self, _: &DirectoryId) -> Result<String> {
		unreachable!()
	}
	async fn capabilities(&self, _: &DirectoryId) -> Result<String> {
		unreachable!()
	}
	async fn operator_link(&self, _: &AgentId) -> Result<String> {
		unreachable!()
	}
	async fn register(&self, _: &Writer<'_>, _: &SessionId, _: &str) -> Result<()> {
		unreachable!()
	}
	async fn grants(&self, _: &SessionId) -> Result<Value> {
		unreachable!()
	}
	async fn revoke(&self, _: &Writer<'_>, _: &SessionId, _: &Grant) -> Result<()> {
		unreachable!()
	}
}
impl Preparation for std::convert::Infallible {
	fn any(&self) -> bool {
		match *self {}
	}
	fn fingerprint(&self) -> [u8; 32] {
		match *self {}
	}
	fn files(&self) -> Vec<&'static str> {
		match *self {}
	}
	fn project(&self) -> Option<(String, String)> {
		match *self {}
	}
	async fn install(self, _: &Writer<'_>, _: &str) -> Result<()> {
		match self {}
	}
}
impl Workspaces for Memory {
	type Inputs = ();
	type Changes = std::convert::Infallible;
	async fn changes(&self, _: &(), _: &Path, _: &str, _: &Bot) -> Result<Self::Changes> {
		unreachable!()
	}
}
impl Storage for Memory {
	async fn finish_removal(&self, _: &Writer<'_>, key: &str, _: &str, digest: &str) -> Result<()> {
		if key == "second" {
			return Err("Interrupted retirement".into());
		}
		assert_eq!((key, digest), ("old", "stopped"));
		assert!(self.running.borrow().empty());
		assert!(!self.removed.replace(true));
		Ok(())
	}
	async fn removals(&self, _: &Path, names: &[Arc<str>]) -> Result<Removals> {
		let mut rows = Removals::new();
		for name in names {
			assert!(matches!(&**name, "old" | "second"));
			let row = (&**name == "second" || !self.removed.get()).then(|| Remaining {
				state: RemovalState::Staged,
				reason: "Removal is incomplete".into(),
			});
			rows.insert(name.to_string(), row);
		}
		Ok(rows)
	}
	async fn release_target(&self, _: &Writer<'_>, _: &str, _: &str) -> Result<Release> {
		unreachable!()
	}
	async fn preview_removal(&self, _: &Writer<'_>, key: &str, _: &str) -> Result<Removal> {
		Ok(Removal {
			project: key.into(),
			directory: format!("bots/.deleting-{key}"),
			volumes: vec![],
			workspaces: vec![],
			verify_session: false,
			running: Running::default(),
			confirm: "stopped".into(),
			after_stop: "stopped".into(),
		})
	}
	async fn remove(&self, _: &Writer<'_>, _: &str, _: &str, _: Option<&str>) -> Result<Value> {
		unreachable!()
	}
}
impl Lifecycle for Memory {
	async fn reset(&self, _: &Writer<'_>, _: &Baseline, _: &[Arc<str>], _: Option<&str>) -> Result<Reset<()>> {
		unreachable!()
	}
}

#[tokio::test]
async fn stop_rechecks_the_instance_and_recovers_a_lost_reply_without_repeating_it() -> Result<()> {
	tokio::task::LocalSet::new().run_until(scenario()).await
}
async fn scenario() -> Result<()> {
	let root = std::env::temp_dir().join(operation()?);
	std::fs::create_dir(&root)?;
	let writer = Writer::acquire(&root)?;
	let controller = Controller::new(PathBuf::new(), UnixDatagram::unbound()?);
	let cfg: Baseline = serde_json::from_value(json!({
		"owner":"pat","bots":{"desk":{"state":"stopped"}}
	}))?;
	host::Managed::created(&writer, "old", "old".into())?;
	let provider = Memory {
		lose_reply: true,
		..Memory::default()
	};
	let (_host, rt) = live::runtime(&provider).await?;
	let deployment = Deployment {
		provider: &provider,
		root: &root,
		cfg: &cfg,
		inputs: &(),
		rt: &rt,
	};
	let steps = [Step::Stop("desk".into())];
	let plan = |apply, confirm| -> Result<_> {
		let mut run = Run::new(
			&controller,
			Caller::Host {
				confirm,
				apply,
				node: None,
				detail: false,
				expected: None,
			},
		)?;
		run.report.managed = host::Managed::read(&root)?;
		run.target(&cfg, cfg.schedule(&Scope::All)?.dependencies)?;
		// Stops run last, after the owner and all other prerequisites were verified.
		run.observe(&Step::Owner, Observation::new(Some("pat".into()), None));
		Ok(run)
	};
	provider.running.replace(Running {
		agent: Some(AgentId("agent".into())),
		session: Some(SessionId("original".into())),
	});
	let survey = async |apply, confirm| {
		let mut run = plan(apply, confirm)?;
		let removed = run.report.managed.retirements(&cfg, &Scope::All);
		run.survey(&deployment, Some(&writer), &steps, removed).await?;
		Ok::<_, crate::deployment::Fault>(run)
	};
	let mut first = plan(true, None)?;
	first.survey(&deployment, Some(&writer), &steps, vec![]).await?;
	let approved = first.approve(&Scope::All).unwrap();
	provider.running.borrow_mut().session = Some(SessionId("replacement".into()));
	first.apply(&deployment, &writer, &steps, approved).await;
	assert!(first.report.blocks_execution());
	assert!(provider.stops.borrow().is_empty());
	let preview = survey(false, None).await?.finish(&root)?.0;
	assert!(preview["target"]["bots"].get("old").is_none());
	assert_eq!(preview["conditions"]["remove/old"]["managed"], true);
	assert_eq!(preview["execution"]["actions"][1]["action"], "destroy");
	assert!(survey(true, None).await.is_err());
	let digest = preview["confirm"].as_str().unwrap();
	let mut queued = survey(true, Some(digest)).await?;
	let approved = queued.approve(&Scope::All).unwrap();
	provider.busy.set(true);
	queued.apply(&deployment, &writer, &steps, approved).await;
	assert!(queued.report.blocks_execution());
	assert!(provider.stops.borrow().is_empty());
	provider.busy.set(false);
	let mut second = survey(true, Some(digest)).await?;
	let approved = second.approve(&Scope::All).unwrap();
	second.apply(&deployment, &writer, &steps, approved).await;
	assert!(second.report.blocks_execution());
	assert!(!provider.removed.get());
	let remaining = survey(false, None).await?.finish(&root)?.0;
	host::Managed::created(&writer, "second", "second".into())?;
	assert!(survey(true, remaining["confirm"].as_str()).await.is_err());
	let changed = survey(false, None).await?.finish(&root)?.0;
	let mut retry = survey(true, changed["confirm"].as_str()).await?;
	let approved = retry.approve(&Scope::All).unwrap();
	retry.apply(&deployment, &writer, &steps, approved).await;
	assert!(provider.removed.get());
	assert!(retry.report.failed());
	let mut records = host::Managed::read(&root)?;
	assert!(!records.owns("old"));
	assert!(records.owns("second"));
	records.forget(&writer, &["second".into()])?;
	// Simulate a crash after deletion but before clearing the record.
	host::Managed::created(&writer, "old", "old".into())?;
	let cleanup = survey(false, None).await?.finish(&root)?.0;
	assert_eq!(cleanup["converged"], false);
	assert_eq!(
		cleanup["summary"],
		"The host administrator can apply the plan to clear the records of removed bots."
	);
	assert_eq!(cleanup["execution"]["actions"][0]["action"], "forget");
	let mut resumed = survey(true, cleanup["confirm"].as_str()).await?;
	let approved = resumed.approve(&Scope::All).unwrap();
	resumed.apply(&deployment, &writer, &steps, approved).await;
	assert!(resumed.report.converged());
	assert!(!host::Managed::read(&root)?.owns("old"));
	assert_eq!(provider.stops.borrow().as_slice(), ["desk"]);
	rt.close(PendingWork::Cancel).await?;
	std::fs::remove_dir_all(root)?;
	Ok(())
}
