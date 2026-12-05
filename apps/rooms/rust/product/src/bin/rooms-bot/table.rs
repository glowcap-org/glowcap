//! A table one file holds, which the serving bot and its turn verbs edit one
//! at a time under a short lock. An edit replaces the file whole, so a reader
//! sees all of an edit or none of it, and the serving bot learns of a verb's
//! edit from the file's new identity without opening it.
use super::{error::Error, store};
use rooms_platform::storage::{Directory, atomic};
use serde::{Serialize, de::DeserializeOwned};
use std::{path::Path, time::Duration};

/// What tells one write of a table's file from the next.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Mark {
	inode: u64,
	changed: (i64, i64),
}

pub trait Table: Default + Serialize + DeserializeOwned {
	/// The directory under the bot's own that holds the file and its lock.
	const DIRECTORY: &'static str;
	const FILE: &'static str;
	/// The most bytes the file holds.
	const MAX_BYTES: usize;

	/// Whether the rows read from the file are ones the table accepts.
	fn valid(&self) -> bool;

	fn read(root: &Path) -> Result<Self, Error> {
		let table: Self =
			store::read_unleased_bounded(&root.join(Self::DIRECTORY), Self::FILE, Self::MAX_BYTES)?.unwrap_or_default();
		if !table.valid() {
			return Err(Error::unreadable(Self::FILE, "the table holds rows it does not accept"));
		}
		Ok(table)
	}

	/// Confirm the visible rename while holding the table lock before its
	/// state authorizes external work. Used on first read after a restart or
	/// a changed file, including recovery from a prior unsettled write.
	fn confirmed(root: &Path) -> Result<Self, Error> {
		Self::edit(root, |table| Ok((std::mem::take(table), false)))
	}

	/// Run `update` on the table under its lock, and write the table when
	/// `update` says it changed.
	fn edit<T>(root: &Path, update: impl FnOnce(&mut Self) -> Result<(T, bool), Error>) -> Result<T, Error> {
		let lock = Directory::open_within(root.join(Self::DIRECTORY), "lock", Duration::from_secs(1))?;
		let mut table = Self::read(root)?;
		let (value, changed) = update(&mut table)?;
		if changed {
			let bytes = store::encode(Self::FILE, &table, Self::MAX_BYTES)?;
			atomic::replace(&lock, Self::FILE, [bytes.as_slice()])?;
		} else {
			// A prior writer may have received an unsettled result after rename.
			// Confirm its visible directory entry before acknowledging a replay.
			lock.sync().map_err(Error::io("confirming a table's write"))?;
		}
		Ok(value)
	}

	/// The mark of the file's last write, or nothing when no edit has written
	/// one. It reads the file's name alone.
	fn mark(root: &Path) -> Result<Option<Mark>, Error> {
		use std::os::unix::fs::MetadataExt;
		match std::fs::symlink_metadata(root.join(Self::DIRECTORY).join(Self::FILE)) {
			Ok(file) => Ok(Some(Mark {
				inode: file.ino(),
				changed: (file.ctime(), file.ctime_nsec()),
			})),
			Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
			Err(error) => Err(Error::io("checking a table's file")(error)),
		}
	}
}
