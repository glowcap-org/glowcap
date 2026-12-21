//! Deployment owns the files selected in baseline/<member>. The existing
//! member CLI owns project initialization, issuance, startup and shutdown.
use super::*;
use rooms_platform::storage;
use std::path::Path;

async fn idle(id: &str) -> Result<()> {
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
	if status["running"] != true
		|| status["status"]["sending"] != 0
		|| status["status"]["open_turns"] != 0
		|| status["status"]["queued"] != 0
	{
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
	pub client: Option<Space>,
	pub agent: Option<String>,
}
impl Session {
	pub fn restart(&self) -> bool {
		self.checkout.is_some() || !self.updates.is_empty() || self.running.is_none()
	}
	pub fn change(&self) -> Option<Change> {
		(self.old.is_some() || self.checkout.is_some() || !self.updates.is_empty() || self.running.is_none()).then(
			|| Change::Prepare {
				previous: self.old.clone(),
				files: self.updates.iter().map(|(file, _)| *file).collect(),
				project: self.checkout.as_ref().map(|c| c.project.clone()),
				session: self.running.clone(),
				agent: self.agent.clone(),
			},
		)
	}
}
pub(super) async fn observe(deployment_state: &Deployment<'_>, name: &str) -> Result<Session> {
	let Deployment {
		root,
		source,
		cfg,
		inputs,
		..
	} = *deployment_state;
	let bots = root.join("bots");
	check_directory(&bots)?;

	let path = bots.join(name);
	check_directory(&path)?;

	let mut updates = Vec::new();
	let current = &path;
	check_directory(&current.join("instructions"))?;
	let spec = cfg.bots[name].running().ok_or("inactive member")?;
	let nickname = spec.nickname(name);
	let mut files = spec.files();
	if nickname != name || path.join("session-nick").try_exists()? {
		files.push(("session-nick", nickname.as_bytes().to_vec()));
	}
	files.extend(inputs.files(source, name)?);
	for (file, bytes) in files {
		let dest = current.join(file);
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
	let checkout = spec.workspace(source, current)?;
	let new_workspace = checkout.is_some();
	let agent = find(current, "bot").await?;
	let running = find(current, "member-session").await?;
	let (old, client) = if let Some(id) = &running {
		let w = bounded(attach(deployment_state.rt, id)).await?;
		let snap = bounded(async { Ok(w.snapshot().await?) }).await?;
		if snap.intent.directories.is_empty() {
			return Err("session has no home directory".into());
		}
		let nick = home(&snap.intent)?
			.nick
			.text()
			.as_str()
			.ok_or("missing nickname")?
			.to_owned();
		((nick != nickname).then_some(nick), Some(w))
	} else {
		(None, None)
	};
	if (!updates.is_empty() || old.is_some() || new_workspace)
		&& let Some(id) = &agent
	{
		idle(id).await?
	}
	Ok(Session {
		client,
		old,
		updates,
		checkout,
		running,
		agent,
	})
}
pub(super) async fn prepare(d: &Deployment<'_>, name: &str, observed: Session) -> Result<()> {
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
	if let Some(old) = old {
		let w = client.ok_or("session disappeared")?;
		let snap = w.snapshot().await?;
		let current = home(&snap.intent)?;
		if current.nick.text().as_str() != Some(&old) {
			return Err("session nickname changed".into());
		}
		let nickname = d.cfg.bots[name].running().ok_or("inactive member")?.nickname(name);
		rooms::send(
			&w,
			snap.revision,
			"chooseDirectoryNickname",
			&[
				current.id.text().as_str().ok_or("missing directory")?.into(),
				nickname.into(),
				"exact".into(),
			],
		)
		.await?
		.release()
		.await?;
	}
	if agent.is_some() && (!updates.is_empty() || new_workspace) {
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
pub(super) async fn start(root: &Path, name: &str) -> Result<()> {
	host::bots(root, "up", &[name]).await
}
pub(super) async fn retirement(root: &Path, name: &str) -> Result<Option<String>> {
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
