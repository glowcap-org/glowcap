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
pub(super) async fn prepare(
	deployment_state: &Deployment<'_>,
	name: &str,
	apply: bool,
	changes: &mut Vec<String>,
) -> Result<bool> {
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
			old = Some((&rename.from, previous));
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
	let checkout = spec.workspace(source, current, changes)?;
	let new_workspace = checkout.is_some();
	let agent = find(current, "bot").await?;
	let running = find(current, "member-session").await?;
	if (!updates.is_empty() || old.is_some() || new_workspace)
		&& let Some(id) = &agent
	{
		idle(id).await?
	}
	if !updates.is_empty() {
		changes.push(format!(
			"install {} and restart {name}",
			updates.iter().map(|(file, _)| *file).collect::<Vec<_>>().join(", ")
		))
	}
	let renaming = old.is_some();
	if let Some((from, prior)) = old {
		changes.push(format!("rename {from} to {name}"));
		if !apply {
			return Ok(false);
		}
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
	} else if running.is_none() || agent.is_none() {
		changes.push(format!("start {name}"));
	}
	if !apply {
		return Ok(false);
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
	let restart = new_workspace || renaming || !updates.is_empty() || agent.is_none() || running.is_none();
	for (file, bytes) in updates {
		host::write(&path.join(file), &bytes)?
	}
	if restart && find(&path, "member-session").await?.is_none() {
		host::bots(root, "init", &["--locator", "http://directory:8080/locator", name]).await?;
	}
	Ok(restart)
}
pub(super) async fn start(root: &Path, name: &str) -> Result<()> {
	host::bots(root, "up", &[name]).await
}
pub(super) async fn retire(root: &Path, name: &str, apply: bool, changes: &mut Vec<String>) -> Result<()> {
	let path = root.join("bots").join(name);
	check_directory(&path)?;
	let agent = find(&path, "bot").await?;
	if agent.is_some() || find(&path, "member-session").await?.is_some() {
		changes.push(format!("stop {name} and retain its identity and volumes"));
		if let Some(id) = agent {
			idle(&id).await?;
		}
		if apply {
			host::bots(root, "down", &[name]).await?;
		}
	}
	Ok(())
}
