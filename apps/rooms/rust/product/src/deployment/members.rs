//! Deployment owns the files selected in baseline/<member>. The existing
//! member CLI owns project initialization, issuance, startup and shutdown.
use super::*;
use rooms_platform::storage;
use std::{fs, path::Path};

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
	old: Option<(String, PathBuf)>,
	updates: Vec<(&'static str, Vec<u8>)>,
	checkout: Option<profile::Checkout>,
	pub running: Option<String>,
	pub agent: Option<String>,
}
impl Session {
	pub fn change(&self) -> Option<Change> {
		(self.old.is_some() || self.checkout.is_some() || !self.updates.is_empty() || self.running.is_none()).then(
			|| Change::Prepare {
				previous: self.old.as_ref().map(|(name, _)| name.clone()),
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
	let mut old = None;
	if let Some(rename) = cfg.rename.iter().find(|r| r.to == name) {
		let previous = bots.join(&rename.from);
		check_directory(&previous)?;
		if previous.exists() {
			if path.exists() {
				return Err(format!("both {} and {name} exist", rename.from).into());
			}
			if previous.join("admin-delete").exists() || previous.join("managed-id").exists() {
				return Err("cannot rename a deletion-authorized member".into());
			}
			old = Some((rename.from.clone(), previous));
		}
	}
	let current = old.as_ref().map_or(&path, |(_, p)| p);
	check_directory(&current.join("instructions"))?;
	let spec = &cfg.bots[name];
	let mut files = spec.files();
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
	if (!updates.is_empty() || old.is_some() || new_workspace)
		&& let Some(id) = &agent
	{
		idle(id).await?
	}
	Ok(Session {
		old,
		updates,
		checkout,
		running,
		agent,
	})
}
pub(super) async fn prepare(root: &Path, name: &str, observed: Session) -> Result<()> {
	let Session {
		old,
		updates,
		checkout,
		running,
		agent,
	} = observed;
	let path = root.join("bots").join(name);
	let new_workspace = checkout.is_some();
	let renaming = old.is_some();
	if let Some((from, prior)) = old {
		let from = &from;
		if running.is_none() && prior.join("project-origin").exists() {
			fs::rename(&prior, &path)?;
		} else {
			let id = running
				.as_ref()
				.ok_or("start the original member session before renaming")?;
			let status: Value = serde_json::from_str(
				&docker(&[
					"exec",
					id,
					"/runtime/bin/glowcap",
					"apps",
					"rooms",
					"session",
					"status",
					"--dir=/session-state",
				])
				.await?,
			)?;
			let home = status["workspace"]["directories"]
				.as_array()
				.and_then(|rows| rows.iter().find(|row| row["home"] == true))
				.ok_or("missing home")?;
			if home["nick"] == *from {
				let dir = home["id"].as_str().ok_or("no home directory")?;
				docker(&[
					"exec",
					id,
					"/runtime/bin/glowcap",
					"apps",
					"rooms",
					"session",
					"command",
					"--dir=/session-state",
					"--",
					"chooseDirectoryNickname",
					dir,
					name,
					"exact",
				])
				.await?;
			} else if home["nick"] != *name {
				return Err("unexpected nickname during rename".into());
			}
			if !prior.join("project-origin").exists() {
				host::write(&prior.join("project-origin"), from.as_bytes())?
			}
			host::bots(root, "down", &[from]).await?;
			fs::rename(&prior, &path)?;
		}
	}
	if agent.is_some() && (!updates.is_empty() || new_workspace) && !renaming {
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
