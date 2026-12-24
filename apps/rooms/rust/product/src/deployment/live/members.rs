//! Deployment owns the files selected in baseline/<member>. The existing
//! member CLI owns project initialization, issuance, startup and shutdown.
use super::*;
async fn status(provider: &impl Workloads, id: &AgentId) -> Result<Value> {
	let status = provider.status(id).await?;
	if status["running"] != true {
		return Err("agent is no longer running".into());
	}
	Ok(status)
}
pub(super) async fn verify_agent(provider: &impl Workloads, id: &AgentId, spec: &profile::Bot) -> Result<()> {
	spec.verify(&status(provider, id).await?, &provider.workdir(spec))
}
pub(in crate::deployment) async fn idle(provider: &impl Workloads, id: &AgentId) -> Result<Value> {
	let status = status(provider, id).await?;
	if status["status"]["sending"] != 0 || status["status"]["open_turns"] != 0 || status["status"]["queued"] != 0 {
		return Err("member has work in progress".into());
	}
	Ok(status)
}
// A stopped project and a live session may use the same provider key.
// Keep their identities distinct throughout review and execution.
enum Origin {
	New,
	Stored(String),
	Live(SessionId),
}
pub(super) struct Session<C> {
	old: Option<String>,
	changes: C,
	origin: Origin,
	pub client: Option<rooms::Member>,
	pub agent: Option<AgentId>,
}
impl<C: Preparation> Session<C> {
	pub fn identity(&self) -> Option<String> {
		match &self.origin {
			Origin::New => None,
			Origin::Stored(key) => Some(format!("project:{key}")),
			Origin::Live(id) => Some(id.review()),
		}
	}
	pub fn restart(&self) -> bool {
		self.changes.any() || self.client.is_none()
	}
	fn needs_prepare(&self) -> bool {
		self.old.is_some() || self.restart()
	}
	pub fn change(&self) -> Option<Change> {
		self.needs_prepare().then(|| Change::Prepare {
			previous: self.old.clone(),
			contents: self.changes.fingerprint(),
			files: self.changes.files(),
			project: self.changes.project(),
			agent: self.agent.as_ref().map(|a| a.0.clone()),
		})
	}
}
pub(super) async fn inspect(
	rt: &Runtime,
	provider: &impl Connections,
	id: &SessionId,
	authority: &str,
	nickname: &str,
	survey: bool,
) -> Result<(rooms::Member, Option<String>)> {
	bounded(async {
		let w = attach(rt, provider, id).await?;
		let snap = w.snapshot().await?;
		let previous = nickname_change(&snap.intent, authority, nickname)?;
		Ok((rooms::Member::new(w, &snap.intent, survey)?, previous))
	})
	.await
}
pub(super) async fn observe<P: Provider>(
	deployment_state: &Deployment<'_, P>,
	schedule::Bot { name, spec }: schedule::Bot<'_>,
	authority: &str,
) -> Result<Session<P::Changes>> {
	let Deployment {
		root, inputs, provider, ..
	} = *deployment_state;

	let changes = provider.changes(inputs, root, name, spec).await?;
	let nickname = spec.nickname(name);
	let running = provider.session(root, name).await?;
	let (old, client) = if let Some(id) = &running {
		let (w, previous) = inspect(
			deployment_state.rt,
			provider,
			id,
			authority,
			nickname,
			provider.cached(),
		)
		.await?;
		(previous, Some(w))
	} else {
		(None, None)
	};
	let mut session = Session {
		client,
		old,
		changes,
		origin: match running {
			Some(id) => Origin::Live(id),
			None => provider.project(root, name)?.map_or(Origin::New, Origin::Stored),
		},
		agent: None,
	};
	// A current session leaves agent discovery to the agent resource.
	if session.needs_prepare() {
		session.agent = provider.agent(root, name).await?;
		if let Some(id) = &session.agent {
			if session.client.is_none() {
				return Err("stop the running agent before restoring its missing session".into());
			}
			spec.preflight(&idle(provider, id).await?)?;
		}
	}
	Ok(session)
}
pub(super) async fn prepare<P: Provider>(
	provider: &P,
	writer: &host::Writer<'_>,
	schedule::Bot { name, spec }: schedule::Bot<'_>,
	authority: &str,
	observed: Session<P::Changes>,
) -> Result<()> {
	let root = writer.root;
	let Session {
		client,
		old,
		changes,
		origin,
		agent,
	} = observed;

	let initialize = matches!(origin, Origin::New);
	if let Some(old) = old {
		let w = client.ok_or("session disappeared")?;
		let nickname = spec.nickname(name);
		rename(&w.space, authority, &old, nickname).await?;
	}
	if let Some(id) = agent
		&& changes.any()
	{
		let Origin::Live(session) = origin else {
			return Err("The session to stop is missing.".into());
		};
		let reviewed = Running {
			agent: Some(id),
			session: Some(session),
		};
		stop(provider, writer, name, &reviewed).await?;
	}
	if initialize {
		provider.initialize(writer, name).await?;
		let project = provider
			.project(root, name)?
			.ok_or("Cannot verify the new bot project.")?;
		host::Managed::created(writer, name, project)?;
	}
	changes.install(writer, name).await?;
	if provider.session(root, name).await?.is_none() {
		provider.start_session(writer, name).await?;
	}
	Ok(())
}
// A progress update or nickname change can outlive the earlier idle
// observation. Take the last sample immediately before shutdown.
pub(super) async fn stop(
	provider: &impl Workloads,
	writer: &host::Writer<'_>,
	name: &str,
	reviewed: &Running,
) -> Result<()> {
	if let Some(id) = &reviewed.agent {
		idle(provider, id).await?;
	}
	provider.stop(writer, name, reviewed).await
}
pub(super) async fn running(root: &Path, name: &str, provider: &impl Workloads) -> Result<Running> {
	let running = provider.running(root, name).await?;
	if let Some(id) = &running.agent {
		idle(provider, id).await?;
	}
	Ok(running)
}
