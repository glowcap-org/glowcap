//! Host-owned projects seed a private working copy once. A later apply
//! preserves edits and never fetches from a bot-controlled repository.
use super::*;
use profile::Bot;
use std::{fs, process::Stdio};
impl Bot {
	fn source(root: &Path, project: &str) -> Result<PathBuf> {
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
		let source = Self::source(root, project)?;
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
