//! The lock on one turn's inbox, which the serving bot and the turn's `fetch`
//! command, a process of its own, take in turn. Its file stands outside the
//! agent's working directory, so a clear or a removal of the inbox leaves it
//! in place, and it goes when its holder lets go ([`Held`]).
use super::unsettled;
use crate::bot::ledger::TurnId;
use rooms_platform::storage::LocalLock;
use rooms_services::session::control::Failure;
use std::{
	ffi::OsStr,
	fs::{File, OpenOptions, TryLockError},
	os::unix::fs::MetadataExt,
	path::{Path, PathBuf},
	pin::pin,
	time::Duration,
};

/// The directory under the bot's own for the lock file of each held inbox.
pub(super) const DIRECTORY: &str = "inbox-locks";
/// How long a waiter leaves the lock before it tries again.
const RETRY: Duration = Duration::from_millis(20);
const UNLOCKED: &str = "the lock on the turn's inbox could not be taken";

/// A turn's inbox, held by this one writer until it is dropped or its process
/// ends.
///
/// The drop removes the lock file and only then lets go of the lock. Whoever
/// had that file open and locks it next finds that it no longer stands at the
/// path, holds nothing through it ([`held`]), and opens the path again. The
/// file at the path stays the holder's until the holder removes it, because
/// only a holder removes one. So one writer at a time holds the inbox,
/// however many wait. A killed holder leaves its file, which the next holder
/// removes, or the next start ([`sweep`]).
pub struct Held {
	_lock: LocalLock,
	path: PathBuf,
}

impl Drop for Held {
	fn drop(&mut self) {
		// best-effort: a file that stays holds nothing once this lock is gone,
		// and the next holder or the next start removes it.
		let _ = std::fs::remove_file(&self.path);
	}
}

/// Hold the inbox of `turn` in the bot directory `root`, once no other
/// process and no other task of this one does, or nothing when `end` comes
/// first ([`outwaited`]). A free inbox is held whatever `end` says. The wait
/// does not hold up the thread, and dropping it ends it.
pub async fn hold(root: &Path, turn: TurnId, end: impl Future<Output = ()>) -> Result<Option<Held>, Failure> {
	let mut end = pin!(end);
	loop {
		if let Some(held) = try_hold(root, turn)? {
			return Ok(Some(held));
		}
		tokio::select! {
			biased;
			() = end.as_mut() => return Ok(None),
			() = tokio::time::sleep(RETRY) => {}
		}
	}
}

/// Why nothing was saved when the wait to hold the inbox ended first.
pub fn outwaited() -> Failure {
	Failure::busy("another save held this turn's inbox for all the time this one had to wait, so nothing was fetched")
}

/// Hold the inbox of `turn` now, or nothing while another holds it.
pub(super) fn try_hold(root: &Path, turn: TurnId) -> Result<Option<Held>, Failure> {
	let directory = root.join(DIRECTORY);
	std::fs::create_dir_all(&directory).map_err(unsettled(UNLOCKED))?;
	let path = directory.join(turn.0.to_string());
	let opened = OpenOptions::new()
		.create(true)
		.truncate(false)
		.write(true)
		.open(&path)
		.map_err(unsettled(UNLOCKED))?;
	held(opened, path)
}

/// Lock the file `opened` at `path`, or nothing while another holds it or
/// when it is not the file that stands at `path` now.
pub(super) fn held(opened: File, path: PathBuf) -> Result<Option<Held>, Failure> {
	let own = opened.metadata().map_err(unsettled(UNLOCKED))?;
	let lock = match LocalLock::try_acquire(opened) {
		Ok(lock) => lock,
		Err(TryLockError::WouldBlock) => return Ok(None),
		Err(TryLockError::Error(error)) => return Err(unsettled(UNLOCKED)(error)),
	};
	match std::fs::metadata(&path) {
		Ok(stands) if (stands.dev(), stands.ino()) == (own.dev(), own.ino()) => Ok(Some(Held { _lock: lock, path })),
		Ok(_) => Ok(None),
		Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
		Err(error) => Err(unsettled(UNLOCKED)(error)),
	}
}

/// The turn a file or directory named by its id stands for, or none for any
/// other name.
pub(super) fn turn_named(name: &OsStr) -> Option<TurnId> {
	name.to_str()?.parse().ok().map(TurnId)
}

/// Remove the lock files killed holders left. One that is held stays, and so
/// does one that cannot be removed, which `failed` is told of.
pub(super) fn sweep(root: &Path, failed: &impl Fn(&Path, &dyn std::fmt::Display)) {
	let directory = root.join(DIRECTORY);
	let files = match std::fs::read_dir(&directory) {
		Ok(files) => files,
		Err(error) if error.kind() == std::io::ErrorKind::NotFound => return,
		Err(error) => return failed(&directory, &error),
	};
	for file in files {
		let file = match file {
			Ok(file) => file,
			Err(error) => {
				failed(&directory, &error);
				continue;
			}
		};
		let Some(turn) = turn_named(&file.file_name()) else {
			continue;
		};
		match try_hold(root, turn) {
			// Letting go of the lock removes its file.
			Ok(held) => drop(held),
			Err(reason) => failed(&file.path(), &reason),
		}
	}
}
