//! Host-owned projects seed a private working copy once. A later apply
//! preserves edits and never fetches from a bot-controlled repository.
use super::*;
use profile::Bot;
use std::fs;

fn source(root: &Path, project: &str) -> Result<PathBuf> {
	let source = std::path::absolute(root.join("projects").join(project))?;
	if !source.join(".git").is_dir() {
		return Err(Fault::Said(format!(
			"projects/{project} must be a local Git repository on the deployment host"
		)));
	}

	Ok(source)
}
pub(super) async fn checkout(spec: &Bot, root: &Path) -> Result<Option<Checkout>> {
	let Some(project) = &spec.project else { return Ok(None) };
	let source = source(root, project)?;
	let commit = head(&source).await?;
	Ok(Some(Checkout {
		source,
		project: project.clone(),
		commit,
	}))
}
pub(super) async fn workspace(spec: &Bot, root: &Path, member: &Path) -> Result<Option<Checkout>> {
	let Some(project) = &spec.project else { return Ok(None) };
	let projects = std::path::absolute(member.join("projects"))?;
	let path = projects.join(project);
	if projects.is_symlink() || path.is_symlink() {
		return Err("refusing a linked bot workspace".into());
	}
	if path.try_exists()? {
		let git = path.join(".git");
		if git.is_symlink() || !git.is_dir() {
			return Err("The host administrator must inspect the existing bot workspace before a retry".into());
		}
		return Ok(None);
	}
	checkout(spec, root).await
}
pub struct Checkout {
	source: PathBuf,
	pub project: String,
	pub commit: String,
}
impl Checkout {
	pub async fn install(self, member: &Path) -> Result<()> {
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
				return Err("The project changed during checkout. A new check will show the new commit.".into());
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
	let mut cmd = git_command(dir, &["rev-parse", "--verify", "HEAD^{commit}"]);
	let (success, bytes) = run(&mut cmd, true, 10).await?;
	if !success {
		return Err("The local project needs a checked-out commit".into());
	}
	Ok(std::str::from_utf8(&bytes)?.trim().to_owned())
}

fn git_command(dir: &Path, args: &[&str]) -> Command {
	// The operator may be running from a Git hook or a different checkout.
	// Never inherit its repository, index, credentials or checkout filters.
	let mut cmd = Command::new("git");
	cmd.current_dir(dir)
		.args(args)
		.env_clear()
		.env("GIT_CONFIG_NOSYSTEM", "1")
		.env("GIT_CONFIG_GLOBAL", "/dev/null")
		.env("GIT_ALLOW_PROTOCOL", "file")
		.env("GIT_TERMINAL_PROMPT", "0")
		.stdin(Stdio::null());
	if let Some(path) = std::env::var_os("PATH") {
		cmd.env("PATH", path);
	}
	cmd
}

async fn git(dir: &Path, args: &[&str], paths: Option<(&Path, &Path)>) -> Result<()> {
	let mut cmd = git_command(dir, args);
	if let Some((source, stage)) = paths {
		cmd.arg(source).arg(stage);
	}
	let (success, _) = run(&mut cmd, false, 300).await?;
	if !success {
		return Err("could not prepare the local Git working copy".into());
	}
	Ok(())
}

#[cfg(test)]
mod tests {
	use super::*;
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
		let spec: Bot = serde_json::from_value(json!({"harness":"claude","permission":"safe","project":"repo"}))?;

		assert!(workspace(&spec, root, &member).await.is_err());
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
		let mut stale = workspace(&spec, root, &member).await?.unwrap();
		stale.commit.clear();
		assert!(stale.install(&member).await.is_err());
		assert!(!member.join("projects/repo").exists());
		let checkout = workspace(&spec, root, &member).await?.unwrap();
		assert!(!member.join("projects/repo").exists());
		checkout.install(&member).await?;
		let copy = member.join("projects/repo");
		assert_eq!(fs::read_to_string(copy.join("note"))?, "original");
		assert!(!fs::read_to_string(copy.join(".git/config"))?.contains("origin"));
		fs::write(copy.join("note"), "edited")?;
		assert_eq!(fs::read_to_string(source.join("note"))?, "original");
		assert!(workspace(&spec, root, &member).await?.is_none());
		assert_eq!(fs::read_to_string(copy.join("note"))?, "edited");
		Ok(())
	}
}
