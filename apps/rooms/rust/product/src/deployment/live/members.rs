//! Deployment owns the files selected in baseline/<member>. The existing
//! member CLI owns project initialization, issuance, startup and shutdown.
use super::*;
use std::path::Path;

async fn status(id: &str) -> Result<Value> {
	let status: Value = serde_json::from_str(
		&docker(&[
			"exec",
			id,
			"/runtime/bin/glowcap",
			"apps",
			"rooms",
			"bot",
			"status",
			"--dir=/bot-state",
		])
		.await?,
	)?;
	if status["running"] != true {
		return Err("agent is no longer running".into());
	}
	Ok(status)
}
pub(super) async fn verify_agent(id: &str, spec: &profile::Bot) -> Result<()> {
	spec.verify(&status(id).await?)
}
async fn idle(id: &str) -> Result<Value> {
	let status = status(id).await?;
	if status["status"]["sending"] != 0 || status["status"]["open_turns"] != 0 || status["status"]["queued"] != 0 {
		return Err("member has work in progress".into());
	}
	Ok(status)
}
pub(super) struct Session {
	old: Option<String>,
	changes: inputs::Changes,
	pub identity: Option<String>,
	pub client: Option<rooms::Member>,
	pub agent: Option<String>,
}
impl Session {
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
			agent: self.agent.clone(),
		})
	}
}
pub(super) async fn inspect(
	rt: &Runtime,
	id: &str,
	authority: &str,
	nickname: &str,
	survey: bool,
) -> Result<(rooms::Member, Option<String>)> {
	bounded(async {
		let w = attach(rt, id).await?;
		let snap = w.snapshot().await?;
		let previous = nickname_change(&snap.intent, authority, nickname)?;
		Ok((rooms::Member::new(w, &snap.intent, survey)?, previous))
	})
	.await
}
pub(super) async fn observe(
	deployment_state: &Deployment<'_>,
	schedule::Bot { name, spec }: schedule::Bot<'_>,
	authority: &str,
	processes: &Processes,
) -> Result<Session> {
	let Deployment { root, inputs, .. } = *deployment_state;
	let path = root.join("bots").join(name);
	let changes = inputs.changes(root, name, spec).await?;
	let nickname = spec.nickname(name);
	let running = processes.member(&path, "member-session").await?;
	let (old, client) = if let Some(id) = &running {
		let (w, previous) = inspect(deployment_state.rt, id, authority, nickname, processes.cached()).await?;
		(previous, Some(w))
	} else {
		(None, None)
	};
	let mut session = Session {
		client,
		old,
		changes,
		identity: match running {
			Some(id) => Some(id),
			None => host::member_project(&path)?,
		},
		agent: None,
	};
	// A current session leaves agent discovery to the agent resource.
	if session.needs_prepare() {
		session.agent = processes.member(&path, "bot").await?;
		if let Some(id) = &session.agent {
			if session.client.is_none() {
				return Err("stop the running agent before restoring its missing session".into());
			}
			spec.preflight(&idle(id).await?)?;
		}
	}
	Ok(session)
}
pub(super) async fn prepare(
	writer: &host::Writer<'_>,
	schedule::Bot { name, spec }: schedule::Bot<'_>,
	authority: &str,
	observed: Session,
) -> Result<()> {
	let root = writer.root;
	let Session {
		client,
		old,
		changes,
		identity,
		agent,
	} = observed;
	let path = root.join("bots").join(name);

	let old_nickname_changed = old.is_some();
	if let Some(old) = old {
		let w = client.ok_or("session disappeared")?;
		let nickname = spec.nickname(name);
		rename(&w.space, authority, &old, nickname).await?;
	}
	if let Some(id) = agent
		&& changes.any()
	{
		// A nickname change can wait for the directory. Do not rely on
		// an idle sample taken before that round trip.
		if old_nickname_changed {
			idle(&id).await?;
		}
		writer.bots("down", &[name]).await?;
	}
	if identity.is_none() {
		writer.bots("init", &[name]).await?;
	}
	changes.install(writer, name).await?;
	if Processes::default().member(&path, "member-session").await?.is_none() {
		writer
			.bots("init", &["--locator", "http://directory:8080/locator", name])
			.await?;
	}
	Ok(())
}
pub(super) async fn running_processes(root: &Path, name: &str, processes: &Processes) -> Result<Option<String>> {
	let path = root.join("bots").join(name);
	let agent = processes.member(&path, "bot").await?;
	let session = processes.member(&path, "member-session").await?;
	if let Some(id) = &agent {
		idle(id).await?;
	}
	Ok((agent.is_some() || session.is_some())
		.then(|| format!("{}:{}", agent.unwrap_or_default(), session.unwrap_or_default())))
}
