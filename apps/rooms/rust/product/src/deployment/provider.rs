//! A survey may cache an inventory for one pass. Apply uses the original
//! provider and re-reads every identity before and after each change.
//! Only the controller can supply the host's exclusive write lease.
use super::{
	Result,
	baseline::{Baseline, profile::Bot},
	host::Writer,
};
use serde_json::Value;
use std::{
	collections::BTreeMap,
	path::{Path, PathBuf},
	sync::Arc,
};

#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
pub(super) struct SessionId(pub String);
impl SessionId {
	pub fn review(&self) -> String {
		format!("session:{}", self.0)
	}
}
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
pub(super) struct DirectoryId(pub String);
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
pub(super) struct AgentId(pub String);

/// The two workloads that one stop affects. Neither can be substituted by key.
#[derive(Default, Clone, PartialEq, Eq, serde::Serialize)]
pub(super) struct Running {
	pub agent: Option<AgentId>,
	pub session: Option<SessionId>,
}
impl Running {
	pub fn empty(&self) -> bool {
		self.agent.is_none() && self.session.is_none()
	}
}

pub(super) trait Workloads: Sized {
	async fn snapshot(&self, root: &Path) -> Result<Self>;
	fn cached(&self) -> bool;
	async fn base(&self, root: &Path) -> Result<(SessionId, DirectoryId)>;
	async fn session(&self, root: &Path, key: &str) -> Result<Option<SessionId>>;
	async fn agent(&self, root: &Path, key: &str) -> Result<Option<AgentId>>;
	fn project(&self, root: &Path, key: &str) -> Result<Option<String>>;
	async fn status(&self, agent: &AgentId) -> Result<Value>;
	fn workdir(&self, spec: &Bot) -> String;
	async fn initialize(&self, writer: &Writer<'_>, key: &str) -> Result<()>;
	async fn start_session(&self, writer: &Writer<'_>, key: &str) -> Result<()>;
	async fn start_agent(&self, writer: &Writer<'_>, key: &str) -> Result<()>;
	async fn running(&self, root: &Path, key: &str) -> Result<Running>;
	async fn stop_agent(&self, writer: &Writer<'_>, agent: &AgentId) -> Result<()>;
	async fn stop(&self, writer: &Writer<'_>, key: &str, reviewed: &Running) -> Result<()>;
}

pub(super) trait Connections {
	fn transport(&self) -> glowcap::RuntimeConfig;
	async fn workspace(&self, session: &SessionId) -> Result<String>;
	async fn locator(&self, directory: &DirectoryId) -> Result<String>;
	async fn capabilities(&self, directory: &DirectoryId) -> Result<String>;
	async fn operator_link(&self, agent: &AgentId) -> Result<String>;
	async fn register(&self, writer: &Writer<'_>, session: &SessionId, name: &str) -> Result<()>;
	async fn grants(&self, session: &SessionId) -> Result<Value>;
	async fn revoke(&self, writer: &Writer<'_>, session: &SessionId, grant: &Grant) -> Result<()>;
}

#[derive(serde::Deserialize, serde::Serialize)]
pub(super) struct Grant {
	pub id: String,
	pub label: String,
	pub slot: u32,
	pub generation: u64,
}

pub(super) trait Preparation {
	fn any(&self) -> bool;
	fn fingerprint(&self) -> [u8; 32];
	fn files(&self) -> Vec<&'static str>;
	fn project(&self) -> Option<(String, String)>;
	async fn install(self, writer: &Writer<'_>, name: &str) -> Result<()>;
}

pub(super) trait Workspaces {
	type Inputs: Default;
	type Changes: Preparation;
	async fn changes(&self, inputs: &Self::Inputs, root: &Path, key: &str, spec: &Bot) -> Result<Self::Changes>;
}

pub(super) enum Reset<T> {
	Preview(Value),
	Rebuilt(T),
}
#[derive(PartialEq, Eq, serde::Serialize)]
pub(super) enum RetiringAgent {
	Running(AgentId),
	Restarting(AgentId),
}
#[derive(PartialEq, Eq)]
pub(super) struct Release {
	pub session: SessionId,
	pub project: String,
	pub generation: String,
	pub agent: Option<RetiringAgent>,
	pub journal: PathBuf,
}
/// Opaque approvals for the surveyed inventory and the same inventory
/// after the agent stops. Staged deletion has no live session to release.
#[derive(serde::Serialize)]
pub(super) struct Removal {
	pub project: String,
	pub directory: String,
	pub volumes: Vec<String>,
	pub workspaces: Vec<String>,
	#[serde(rename = "verifySession")]
	pub verify_session: bool,
	#[serde(skip)]
	pub running: Running,
	#[serde(skip)]
	pub confirm: String,
	#[serde(skip)]
	pub after_stop: String,
}
#[derive(serde::Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub(super) enum RemovalState {
	Active,
	Staged,
	Blocked,
}
#[derive(serde::Deserialize)]
pub(super) struct Remaining {
	pub state: RemovalState,
	pub reason: String,
}
pub(super) type Removals = BTreeMap<String, Option<Remaining>>;

pub(super) trait Storage {
	async fn finish_removal(&self, writer: &Writer<'_>, key: &str, generation: &str, digest: &str) -> Result<()>;
	async fn preview_removal(&self, writer: &Writer<'_>, key: &str, generation: &str) -> Result<Removal>;
	async fn removals(&self, root: &Path, names: &[Arc<str>]) -> Result<Removals>;
	async fn release_target(&self, writer: &Writer<'_>, key: &str, generation: &str) -> Result<Release>;
	async fn remove(&self, writer: &Writer<'_>, key: &str, generation: &str, confirm: Option<&str>) -> Result<Value>;
}
pub(super) trait Lifecycle: Workspaces + Storage {
	async fn reset(
		&self,
		writer: &Writer<'_>,
		cfg: &Baseline,
		removals: &[Arc<str>],
		confirm: Option<&str>,
	) -> Result<Reset<Self::Inputs>>;
}
pub(super) trait Provider: Workloads + Connections + Lifecycle {}
