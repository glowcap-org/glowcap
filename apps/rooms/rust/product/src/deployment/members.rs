//! Deployment owns the files selected in baseline/<member>. The existing
//! member CLI owns project initialization, issuance, startup and shutdown.
use super::*;
use rooms_platform::storage;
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
async fn idle(id: &str) -> Result<()> {
	let status = status(id).await?;
	if status["status"]["sending"] != 0 || status["status"]["open_turns"] != 0 || status["status"]["queued"] != 0 {
		return Err("member has work in progress".into());
	}
	Ok(())
}
fn check_directory(path: &Path) -> Result<()> {
	if path.is_symlink() || path.exists() && !path.is_dir() {
		return Err(format!("expected a private directory at {}", path.display()).into());
	}
	Ok(())
}
pub(super) struct Session {
	old: Option<String>,
	updates: Vec<(&'static str, Vec<u8>)>,
	checkout: Option<profile::Checkout>,
	pub running: Option<String>,
	pub client: Option<rooms::Member>,
	pub agent: Option<String>,
}
impl Session {
	pub fn restart(&self) -> bool {
		self.checkout.is_some() || !self.updates.is_empty() || self.running.is_none()
	}
	fn needs_prepare(&self) -> bool {
		self.old.is_some() || self.restart()
	}
	pub fn change(&self) -> Option<Change> {
		self.needs_prepare().then(|| Change::Prepare {
			previous: self.old.clone(),
			contents: inputs::fingerprint(&self.updates),
			files: self.updates.iter().map(|(file, _)| *file).collect(),
			project: self.checkout.as_ref().map(|c| (c.project.clone(), c.commit.clone())),
			session: self.running.clone(),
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
	name: &str,
	authority: &str,
	survey: bool,
) -> Result<Session> {
	let Deployment { root, cfg, inputs, .. } = *deployment_state;
	let bots = root.join("bots");
	check_directory(&bots)?;

	let path = bots.join(name);
	check_directory(&path)?;

	let mut updates = Vec::new();
	check_directory(&path.join("instructions"))?;
	let spec = cfg.bots[name].running().ok_or("inactive member")?;
	let nickname = spec.nickname(name);
	let mut files = spec.files();
	if nickname != name || path.join("session-nick").try_exists()? {
		files.push(("session-nick", nickname.as_bytes().to_vec()));
	}
	files.extend(inputs.files(root, name)?);
	for (file, bytes) in files {
		let dest = path.join(file);
		if dest.is_symlink() {
			return Err("refusing to replace a linked member file".into());
		}
		let previous = storage::read(&dest, 1024 * 1024)?;
		if file == "bot.env"
			&& let Some(bytes) = &previous
		{
			profile::check_environment(bytes)?;
		}
		if previous.as_ref() != Some(&bytes) {
			updates.push((file, bytes));
		}
	}
	let checkout = spec.workspace(root, &path).await?;
	if let Some(c) = &checkout
		&& let Some(expected) = inputs.commits.get(&c.project)
		&& *expected != c.commit
	{
		return Err("Project changed since reset confirmation. Review the new checkout before applying.".into());
	}
	let running = find(&path, "member-session").await?;
	let (old, client) = if let Some(id) = &running {
		let (w, previous) = inspect(deployment_state.rt, id, authority, nickname, survey).await?;
		(previous, Some(w))
	} else {
		(None, None)
	};
	let mut session = Session {
		client,
		old,
		updates,
		checkout,
		running,
		agent: None,
	};
	// A current session leaves agent discovery to the agent resource.
	if session.needs_prepare() {
		session.agent = find(&path, "bot").await?;
		if let Some(id) = &session.agent {
			if session.running.is_none() {
				return Err("stop the running agent before restoring its missing session".into());
			}
			idle(id).await?
		}
	}
	Ok(session)
}
pub(super) async fn prepare(d: &Deployment<'_>, name: &str, authority: &str, observed: Session) -> Result<()> {
	let root = d.root;
	let Session {
		client,
		old,
		updates,
		checkout,
		running: _,
		agent,
	} = observed;
	let path = root.join("bots").join(name);
	let new_workspace = checkout.is_some();
	let old_nickname_changed = old.is_some();
	if let Some(old) = old {
		let w = client.ok_or("session disappeared")?;
		let nickname = d.cfg.bots[name].running().ok_or("inactive member")?.nickname(name);
		rename(&w.space, authority, &old, nickname).await?;
	}
	if let Some(id) = agent
		&& (!updates.is_empty() || new_workspace)
	{
		// A nickname change can wait for the directory. Do not rely on
		// an idle sample taken before that round trip.
		if old_nickname_changed {
			idle(&id).await?;
		}
		host::bots(root, "down", &[name]).await?;
	}
	if !path.join("project-id").exists() {
		host::bots(root, "init", &[name]).await?;
	}
	if let Some(checkout) = checkout {
		checkout.install(&path).await?;
	}

	for (file, bytes) in updates {
		host::write(&path.join(file), &bytes)?
	}
	if find(&path, "member-session").await?.is_none() {
		host::bots(root, "init", &["--locator", "http://directory:8080/locator", name]).await?;
	}
	Ok(())
}
pub(super) async fn running_processes(root: &Path, name: &str) -> Result<Option<String>> {
	let path = root.join("bots").join(name);
	check_directory(&path)?;
	let agent = find(&path, "bot").await?;
	let session = find(&path, "member-session").await?;
	if let Some(id) = &agent {
		idle(id).await?;
	}
	Ok((agent.is_some() || session.is_some())
		.then(|| format!("{}:{}", agent.unwrap_or_default(), session.unwrap_or_default())))
}
