//! Directory work a process needs before it starts. The runner does it for
//! a harness, and the bot's own adapter does it for the agent its plug
//! starts, so a plug and an adapter stay free of file system effects.
use std::{os::unix::fs::symlink, path::PathBuf};

/// One step of the work.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Prepare {
	/// Create the directory and its parents.
	Dir(PathBuf),
	/// Make `at` a symbolic link to `target`. The target must exist.
	Link { target: PathBuf, at: PathBuf },
	/// Write `contents` to `at`, replacing what was there.
	File { at: PathBuf, contents: String },
}

impl Prepare {
	/// Do `steps` in order, or say which one failed. Each step is idempotent,
	/// so a process started again repeats its work.
	pub fn all(steps: &[Prepare]) -> Result<(), String> {
		for step in steps {
			step.run()?;
		}
		Ok(())
	}

	fn run(&self) -> Result<(), String> {
		match self {
			Prepare::Dir(path) => {
				std::fs::create_dir_all(path).map_err(|error| format!("could not create {}: {error}", path.display()))
			}
			Prepare::Link { target, at } => {
				if !target.exists() {
					return Err(format!("{} does not exist", target.display()));
				}
				if std::fs::read_link(at).is_ok_and(|current| current == *target) {
					return Ok(());
				}
				match std::fs::remove_file(at) {
					Ok(()) => {}
					Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
					Err(error) => return Err(format!("could not replace {}: {error}", at.display())),
				}
				symlink(target, at).map_err(|error| format!("could not link {}: {error}", at.display()))
			}
			Prepare::File { at, contents } => {
				let (Some(directory), Some(name)) = (at.parent(), at.file_name().and_then(|name| name.to_str())) else {
					return Err(format!("{} is not a file path", at.display()));
				};
				rooms_platform::storage::atomic::replace_at(directory, name, [contents.as_bytes()]).map_err(|failure| {
					let (rooms_application::documents::WriteFailure::Unchanged(error)
					| rooms_application::documents::WriteFailure::Indeterminate(error)) = failure;
					format!("could not write {}: {error}", at.display())
				})
			}
		}
	}
}

#[cfg(test)]
#[test]
fn preparation_creates_directories_and_replaces_a_stale_link() {
	let dir = rooms_testing::scratch::Scratch::create("bot-runner-prepare");
	let (made, target, other, at) = (
		dir.join("a/b"),
		dir.join("auth"),
		dir.join("other"),
		dir.join("a/b/link"),
	);
	std::fs::write(&target, "x").unwrap();
	std::fs::write(&other, "y").unwrap();
	let link = |target: &std::path::Path| Prepare::Link {
		target: target.to_owned(),
		at: at.clone(),
	};
	Prepare::all(&[Prepare::Dir(made), link(&other)]).unwrap();
	Prepare::all(&[link(&target)]).unwrap();
	Prepare::all(&[link(&target)]).unwrap();
	assert_eq!(std::fs::read_link(&at).unwrap(), target);
	assert!(Prepare::all(&[link(&dir.join("absent"))]).is_err());
}
