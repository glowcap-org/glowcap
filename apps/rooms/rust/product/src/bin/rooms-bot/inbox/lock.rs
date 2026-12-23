//! The lock on one turn's inbox, which the serving bot and the turn's `fetch`
//! command, a process of its own, take in turn. Its file stands outside the
//! agent's working directory and outlives the inbox it guards, so a clear or
//! a removal of the inbox leaves it in place.
use super::unsettled;
use crate::bot::ledger::TurnId;
use rooms_platform::storage::LocalLock;
use rooms_services::session::control::Failure;
use std::{
	ffi::OsStr,
	fs::{OpenOptions, TryLockError},
	os::unix::fs::MetadataExt,
	path::{Path, PathBuf},
	time::Duration,
};

/// The directory under the bot's own that holds one lock file per turn.
pub(super) const DIRECTORY: &str = "inbox-locks";
/// How long a waiter leaves the lock before it tries again.
const RETRY: Duration = Duration::from_millis(20);
const UNLOCKED: &str = "the lock on the turn's inbox could not be taken";

/// A turn's inbox, held by this one writer until it is dropped or its process
/// ends.
pub struct Held {
	_lock: LocalLock,
	file: PathBuf,
}

impl Held {
	/// Remove the lock file of a turn that is over, after its inbox. A waiter
	/// makes a new one, and finds the turn ended once it holds that.
	pub(super) fn retire(self) -> Result<(), Failure> {
		std::fs::remove_file(&self.file).map_err(unsettled("the inbox's lock file could not be removed"))
	}
}

/// Hold the inbox of `turn` in the bot directory `root`, once no other
/// process and no other task of this one does. It waits without holding up
/// the thread, and dropping it ends the wait.
pub async fn hold(root: &Path, turn: TurnId) -> Result<Held, Failure> {
	loop {
		if let Some(held) = try_hold(root, turn)? {
			return Ok(held);
		}
		tokio::time::sleep(RETRY).await;
	}
}

/// Hold the inbox of `turn` now, or nothing while another holds it. The lock
/// counts only on the file that stands at the path, so whoever waited on one
/// that its holder removed ([`Held::retire`]) holds nothing.
pub(super) fn try_hold(root: &Path, turn: TurnId) -> Result<Option<Held>, Failure> {
	let directory = root.join(DIRECTORY);
	std::fs::create_dir_all(&directory).map_err(unsettled(UNLOCKED))?;
	let file = directory.join(turn.0.to_string());
	let lock = OpenOptions::new()
		.create(true)
		.truncate(false)
		.write(true)
		.open(&file)
		.map_err(unsettled(UNLOCKED))?;
	let opened = lock.metadata().map_err(unsettled(UNLOCKED))?;
	match LocalLock::try_acquire(lock) {
		Ok(lock) => match std::fs::metadata(&file) {
			Ok(stands) if (stands.dev(), stands.ino()) == (opened.dev(), opened.ino()) => {
				Ok(Some(Held { _lock: lock, file }))
			}
			Ok(_) => Ok(None),
			Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
			Err(error) => Err(unsettled(UNLOCKED)(error)),
		},
		Err(TryLockError::WouldBlock) => Ok(None),
		Err(TryLockError::Error(error)) => Err(unsettled(UNLOCKED)(error)),
	}
}

/// The turn a file or directory named by its id stands for, or none for any
/// other name.
pub(super) fn turn_named(name: &OsStr) -> Option<TurnId> {
	name.to_str()?.parse().ok().map(TurnId)
}

/// Remove the lock file of every turn that is not in `open` and that nothing
/// holds.
pub(super) fn retire_finished(root: &Path, open: &[TurnId]) -> Result<(), Failure> {
	let unread = unsettled("the inbox locks could not be read");
	let files = match std::fs::read_dir(root.join(DIRECTORY)) {
		Ok(files) => files,
		Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
		Err(error) => return Err(unread(error)),
	};
	for file in files {
		let turn = turn_named(&file.map_err(&unread)?.file_name()).filter(|turn| !open.contains(turn));
		if let Some(turn) = turn
			&& let Some(held) = try_hold(root, turn)?
		{
			held.retire()?;
		}
	}
	Ok(())
}
