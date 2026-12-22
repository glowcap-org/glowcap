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
		let mut env = format!(
			"GLOWCAP_ROOMS_BOT_HARNESS={}\nGLOWCAP_ROOMS_BOT_PERMISSION={}\nGLOWCAP_ROOMS_BOT_SESSION_SCOPE=bot\nGLOWCAP_ROOMS_BOT_EXTENSIONS=none\nGLOWCAP_ROOMS_BOT_WATCH_DETAIL=outline\n",
			self.harness, self.permission
		);
		let mut compose = json!({"services":{"bot":{}}});
		if let Some(project) = &self.project {
			let target = format!("/workspace/{project}");
			env.push_str(&format!("GLOWCAP_ROOMS_BOT_WORKDIR={target}\n"));
			compose["services"]["bot"]["volumes"] = json!([{"type":"bind","source":format!("./projects/{project}"),"target":target,"bind":{"create_host_path":false}}]);
		}
		vec![
			("bot.env", env.into_bytes()),
			("workspace.compose.yml", compose.to_string().into_bytes()),
		]
	}

	fn source(&self, root: &Path, project: &str) -> Result<PathBuf> {
		let source = std::path::absolute(root.join("projects").join(project))?;
		if !source.join(".git").is_dir() {
			return Err(format!("bind projects/{project} to a local Git repository on the deployment host").into());
		}

		Ok(source)
	}
	pub fn check_source(&self, root: &Path) -> Result<()> {
		if let Some(project) = &self.project {
			self.source(root, project)?;
		}
		Ok(())
	}
	pub(super) fn workspace(&self, root: &Path, member: &Path) -> Result<Option<Checkout>> {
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
		let source = self.source(root, project)?;
		Ok(Some(Checkout {
			source,
			project: project.clone(),
		}))
	}
}
pub(super) struct Checkout {
	source: PathBuf,
	pub(super) project: String,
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

async fn git(dir: &Path, args: &[&str], paths: Option<(&Path, &Path)>) -> Result<()> {
	let mut cmd = tokio::process::Command::new("git");
	cmd.current_dir(dir)
		.args(args)
		.env("GIT_ALLOW_PROTOCOL", "file")
		.env("GIT_TERMINAL_PROMPT", "0")
		.kill_on_drop(true)
		.stdin(Stdio::null())
		.stdout(Stdio::null())
		.stderr(Stdio::null());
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

		assert!(spec.workspace(root, &member).is_err());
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
		let checkout = spec.workspace(root, &member)?.unwrap();
		assert!(!member.exists());
		checkout.install(&member).await?;
		let copy = member.join("projects/repo");
		assert_eq!(fs::read_to_string(copy.join("note"))?, "original");
		assert!(!fs::read_to_string(copy.join(".git/config"))?.contains("origin"));
		fs::write(copy.join("note"), "edited")?;
		assert_eq!(fs::read_to_string(source.join("note"))?, "original");
		assert!(spec.workspace(root, &member)?.is_none());
		assert_eq!(fs::read_to_string(copy.join("note"))?, "edited");
		Ok(())
	}
}
