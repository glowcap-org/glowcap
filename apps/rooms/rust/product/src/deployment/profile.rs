//! The saved target names projects. Only the host can bind those names to
//! local repositories. Never fetch into or reset an agent's working copy.
use super::*;
use std::fs;
use std::path::PathBuf;
use std::process::Stdio;

#[derive(Deserialize, serde::Serialize, Clone, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub(super) enum Members {
	All,
	#[serde(untagged)]
	Named(Vec<String>),
}
impl Default for Members {
	fn default() -> Self {
		Self::Named(Vec::new())
	}
}
impl Members {
	pub(super) fn includes(&self, name: &str) -> bool {
		match self {
			Self::All => true,
			Self::Named(names) => names.iter().any(|member| member == name),
		}
	}
}

#[derive(Deserialize, serde::Serialize, Clone, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub(super) struct Bot {
	#[serde(default, skip_serializing_if = "Option::is_none")]
	nickname: Option<String>,
	harness: String,
	permission: String,
	project: Option<String>,
}

// A deployment may adopt a hand-configured member. Do not discard private
// settings or credentials when taking ownership of the generated file.
pub(super) fn check_environment(bytes: &[u8]) -> Result<()> {
	for line in std::str::from_utf8(bytes)?.lines().map(str::trim) {
		if line.is_empty() || line.starts_with('#') {
			continue;
		}
		let key = line
			.split_once('=')
			.and_then(|(k, _)| k.strip_prefix("GLOWCAP_ROOMS_BOT_"));
		if !matches!(
			key,
			Some("HARNESS" | "PERMISSION" | "SESSION_SCOPE" | "EXTENSIONS" | "WATCH_DETAIL" | "WORKDIR")
		) {
			return Err("bot.env has additional settings. Move them to the private Compose override before adopting this member".into());
		}
	}
	Ok(())
}

impl Bot {
	fn workdir(&self) -> String {
		self.project.as_ref().map_or_else(
			|| "/bot-state/agent-workspace".into(),
			|name| format!("/workspace/{name}"),
		)
	}
	pub fn verify(&self, report: &Value) -> Result<()> {
		let live = &report["status"];
		let saved = &report["agent"];
		if live["harness"] != self.harness
			|| live["permission"] != self.permission
			|| saved["session_scope"] != "bot"
			|| saved["extensions"] != "none"
			|| saved["watch_detail"] != "outline"
			|| saved["workdir"] != self.workdir()
		{
			return Err("Bot settings differ from the target. Check Compose overrides and restart the bot with the saved settings".into());
		}
		Ok(())
	}
	pub fn nickname<'a>(&'a self, key: &'a str) -> &'a str {
		self.nickname.as_deref().unwrap_or(key)
	}
	pub(super) fn validate(&self) -> Result<()> {
		match (self.harness.as_str(), self.permission.as_str()) {
			("claude", "safe") | ("claude" | "codex" | "pi", "full") => {}
			_ => return Err("choose safe or full for Claude and full for Codex or Pi".into()),
		}
		if let Some(name) = &self.project
			&& (name.is_empty()
				|| name.len() > 64
				|| !name.as_bytes()[0].is_ascii_alphanumeric()
				|| !name
					.bytes()
					.all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_')))
		{
			return Err("use a local project name, not a path".into());
		}
		Ok(())
	}

	pub(super) fn files(&self) -> Vec<(&'static str, Vec<u8>)> {
		// The generated overlay is last in Compose precedence. An earlier
		// override's environment cannot silently supersede bot.env.
		let mut settings = std::collections::BTreeMap::from([
			("HARNESS", self.harness.clone()),
			("PERMISSION", self.permission.clone()),
			("SESSION_SCOPE", "bot".into()),
			("EXTENSIONS", "none".into()),
			("WATCH_DETAIL", "outline".into()),
		]);
		let mut compose = json!({"services":{"bot":{}}});
		if let Some(project) = &self.project {
			let target = self.workdir();
			settings.insert("WORKDIR", target.clone());
			compose["services"]["bot"]["volumes"] = json!([{"type":"bind","source":format!("./projects/{project}"),"target":target,"bind":{"create_host_path":false}}]);
		} else {
			// Omitting WORKDIR would reuse the path saved by the previous
			// process, even after its project mount has been removed.
			compose["services"]["bot"]["command"] = json!(["--dir=/bot-state", "--no-workdir"]);
		}
		let mut env = String::new();
		for (field, value) in settings {
			let key = format!("GLOWCAP_ROOMS_BOT_{field}");
			env.push_str(&format!("{key}={value}\n"));
			compose["services"]["bot"]["environment"][key] = Value::String(value);
		}
		vec![
			("bot.env", env.into_bytes()),
			("workspace.compose.yml", compose.to_string().into_bytes()),
		]
	}

	fn source(&self, root: &Path, project: &str) -> Result<PathBuf> {
		let source = std::path::absolute(root.join("projects").join(project))?;
		if !source.join(".git").is_dir() {
			return Err(Fault::Said(format!(
				"bind projects/{project} to a local Git repository on the deployment host"
			)));
		}

		Ok(source)
	}
	pub async fn checkout(&self, root: &Path) -> Result<Option<Checkout>> {
		let Some(project) = &self.project else { return Ok(None) };
		let source = self.source(root, project)?;
		let commit = head(&source).await?;
		Ok(Some(Checkout {
			source,
			project: project.clone(),
			commit,
		}))
	}
	pub(super) async fn workspace(&self, root: &Path, member: &Path) -> Result<Option<Checkout>> {
		let Some(project) = &self.project else { return Ok(None) };
		let projects = std::path::absolute(member.join("projects"))?;
		let path = projects.join(project);
		if projects.is_symlink() || path.is_symlink() {
			return Err("refusing a linked bot workspace".into());
		}
		if path.try_exists()? {
			let git = path.join(".git");
			if git.is_symlink() || !git.is_dir() {
				return Err("inspect the existing bot workspace before retrying".into());
			}
			return Ok(None);
		}
		self.checkout(root).await
	}
}
pub(super) struct Checkout {
	source: PathBuf,
	pub(super) project: String,
	pub(super) commit: String,
}
impl Checkout {
	pub(super) async fn install(self, member: &Path) -> Result<()> {
		let projects = std::path::absolute(member.join("projects"))?;
		let path = projects.join(&self.project);
		if projects.is_symlink() || path.try_exists()? || path.is_symlink() {
			return Err("workspace changed during preparation".into());
		}
		fs::create_dir_all(&projects)?;
		let stage = projects.join(format!(".clone-{}", operation().map_err(|_| "cannot stage checkout")?));
		fs::create_dir(&stage)?;
		let result = async {
			git(
				&projects,
				&["clone", "--quiet", "--no-local", "--single-branch", "--"],
				Some((&self.source, &stage)),
			)
			.await?;
			if head(&stage).await? != self.commit {
				return Err("The project changed during checkout. Review the new commit.".into());
			}
			git(&stage, &["remote", "remove", "origin"], None).await?;
			fs::rename(&stage, &path)?;
			Ok(())
		}
		.await;
		if result.is_err() {
			let _ = fs::remove_dir_all(&stage);
		}
		result
	}
}

async fn head(dir: &Path) -> Result<String> {
	let output = tokio::time::timeout(
		Duration::from_secs(10),
		git_command(dir, &["rev-parse", "--verify", "HEAD^{commit}"])
			.stdout(Stdio::piped())
			.output(),
	)
	.await??;
	if !output.status.success() {
		return Err("The local project needs a checked-out commit".into());
	}
	Ok(std::str::from_utf8(&output.stdout)?.trim().to_owned())
}

fn git_command(dir: &Path, args: &[&str]) -> tokio::process::Command {
	let mut cmd = tokio::process::Command::new("git");
	cmd.current_dir(dir)
		.args(args)
		.env("GIT_ALLOW_PROTOCOL", "file")
		.env("GIT_TERMINAL_PROMPT", "0")
		.kill_on_drop(true)
		.stdin(Stdio::null())
		.stdout(Stdio::null())
		.stderr(Stdio::null());
	cmd
}
async fn git(dir: &Path, args: &[&str], paths: Option<(&Path, &Path)>) -> Result<()> {
	let mut cmd = git_command(dir, args);
	if let Some((source, stage)) = paths {
		cmd.arg(source).arg(stage);
	}
	if !tokio::time::timeout(Duration::from_secs(300), cmd.status())
		.await??
		.success()
	{
		return Err("could not prepare the local Git working copy".into());
	}
	Ok(())
}

#[cfg(test)]
mod tests {
	use super::*;

	fn bot(project: &str) -> Bot {
		Bot {
			nickname: None,
			harness: "claude".into(),
			permission: "safe".into(),
			project: Some(project.into()),
		}
	}

	#[test]
	fn only_named_projects_and_explicit_permissions_reach_compose() {
		for name in ["", ".", "..", "/etc", "a/b", "x\nY=1", "a:b", "$HOME", "-x"] {
			assert!(bot(name).validate().is_err());
		}
		assert!(check_environment(b"EXTRA=keep").is_err());
		assert!(check_environment(b"GLOWCAP_ROOMS_BOT_HARNESS=pi\n").is_ok());
		let mut spec = bot("repo");
		spec.harness = "pi".into();
		assert!(spec.validate().is_err());
		spec.permission = "full".into();
		spec.validate().unwrap();
		let files = spec.files();
		let mount: Value = serde_json::from_slice(&files[1].1).unwrap();
		assert_eq!(mount["services"]["bot"]["volumes"][0]["source"], "./projects/repo");
		for line in std::str::from_utf8(&files[0].1).unwrap().lines() {
			let (key, value) = line.split_once('=').unwrap();
			assert_eq!(mount["services"]["bot"]["environment"][key], value);
		}
	}
	#[test]
	fn removing_a_project_clears_the_stored_workdir() {
		let mut spec = bot("repo");
		spec.project = None;
		let files = spec.files();
		let overlay: Value = serde_json::from_slice(&files[1].1).unwrap();
		assert_eq!(
			overlay["services"]["bot"]["command"],
			json!(["--dir=/bot-state", "--no-workdir"])
		);
		assert!(overlay["services"]["bot"]["volumes"].is_null());
	}
	#[test]
	fn a_saved_permission_does_not_prove_the_running_permission() {
		let mut report = json!({"status":{"harness":"claude","permission":"full"},"agent":{"permission":"safe","session_scope":"bot","extensions":"none","watch_detail":"outline","workdir":"/workspace/repo"}});
		assert!(bot("repo").verify(&report).is_err());
		report["status"]["permission"] = json!("safe");
		assert!(bot("repo").verify(&report).is_ok());
	}

	#[tokio::test]
	async fn project_is_private_and_repairs_preserve_local_edits() -> Result<()> {
		let root = std::env::temp_dir().join(format!("rooms-{}", operation().unwrap()));
		fs::create_dir(&root)?;
		let result = exercise(&root).await;
		fs::remove_dir_all(root)?;
		result
	}

	async fn exercise(root: &Path) -> Result<()> {
		let source = root.join("projects/repo");
		let member = root.join("bots/scout");
		let spec = bot("repo");

		assert!(spec.workspace(root, &member).await.is_err());
		fs::create_dir_all(&source)?;
		git(&source, &["init", "-q"], None).await?;
		fs::write(source.join("note"), "original")?;
		git(&source, &["add", "note"], None).await?;
		git(
			&source,
			&[
				"-c",
				"user.name=Test",
				"-c",
				"user.email=test@example.invalid",
				"-c",
				"commit.gpgsign=false",
				"commit",
				"-qm",
				"first",
			],
			None,
		)
		.await?;
		let mut stale = spec.workspace(root, &member).await?.unwrap();
		stale.commit.clear();
		assert!(stale.install(&member).await.is_err());
		assert!(!member.join("projects/repo").exists());
		let checkout = spec.workspace(root, &member).await?.unwrap();
		assert!(!member.join("projects/repo").exists());
		checkout.install(&member).await?;
		let copy = member.join("projects/repo");
		assert_eq!(fs::read_to_string(copy.join("note"))?, "original");
		assert!(!fs::read_to_string(copy.join(".git/config"))?.contains("origin"));
		fs::write(copy.join("note"), "edited")?;
		assert_eq!(fs::read_to_string(source.join("note"))?, "original");
		assert!(spec.workspace(root, &member).await?.is_none());
		assert_eq!(fs::read_to_string(copy.join("note"))?, "edited");
		Ok(())
	}
}
