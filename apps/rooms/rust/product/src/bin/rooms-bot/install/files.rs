//! File effects shared by the login service installers. A short directory
//! lock serializes our commands without adding another persistent file.
use super::Error;
use nix::libc::{O_NOFOLLOW, O_NONBLOCK};
use std::{
	fs::{self, File, OpenOptions, TryLockError},
	io::{ErrorKind, Write},
	os::unix::fs::{DirBuilderExt, OpenOptionsExt},
	path::{Path, PathBuf},
};

const MAX_UNIT_BYTES: usize = 64 * 1024;

#[derive(Debug)]
pub(super) struct LockedDirectory(File);

impl Drop for LockedDirectory {
	fn drop(&mut self) {
		// A concurrent child launch can briefly inherit the open description.
		// Release our lock even if closing this descriptor is not the last close.
		if let Err(error) = self.0.unlock() {
			eprintln!("rooms-bot: releasing service directory lock: {error}");
		}
	}
}

fn parent(file: &Path) -> Result<&Path, Error> {
	file.parent()
		.ok_or_else(|| Error::Usage("the service file needs a parent directory".into()))
}

pub(super) fn prepare(file: &Path, bytes: usize) -> Result<LockedDirectory, Error> {
	if bytes > MAX_UNIT_BYTES {
		return Err(Error::Usage(
			"the generated service file is too large. Use a shorter --path".into(),
		));
	}
	let parent = parent(file)?;
	rooms_platform::storage::create_directory(parent).map_err(Error::io("creating the service directory"))?;
	let directory = File::open(parent).map_err(Error::io("opening the service directory"))?;
	lock(directory, file)
}

pub(super) fn lock_existing(file: &Path) -> Result<Option<LockedDirectory>, Error> {
	match File::open(parent(file)?) {
		Ok(directory) => lock(directory, file).map(Some),
		Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
		Err(error) => Err(Error::io("opening the service directory")(error)),
	}
}

fn lock(directory: File, file: &Path) -> Result<LockedDirectory, Error> {
	match directory.try_lock() {
		Ok(()) => (),
		Err(TryLockError::WouldBlock) => {
			return Err(Error::io("locking the service directory")(
				std::io::Error::from_raw_os_error(nix::libc::EAGAIN),
			));
		}
		Err(TryLockError::Error(error)) => return Err(Error::io("locking the service directory")(error)),
	}
	let directory = LockedDirectory(directory);
	let recovery = recovery_directory(file);
	match fs::symlink_metadata(&recovery) {
		Ok(_) => return Err(recovery_error(&recovery, "a recovery directory already exists")),
		Err(e) if e.kind() == ErrorKind::NotFound => (),
		Err(e) => return Err(recovery_error(&recovery, e)),
	}
	Ok(directory)
}

fn recovery_directory(file: &Path) -> PathBuf {
	let mut recovery = file.as_os_str().to_owned();
	recovery.push(".removing");
	PathBuf::from(recovery)
}

fn recovery_error(dir: &Path, cause: impl std::fmt::Display) -> Error {
	Error::Usage(format!(
		"inspect {} and move the recovery directory aside before retrying: {cause}",
		dir.join("original").display()
	))
}

pub(super) fn existing(path: &Path) -> Result<Option<Vec<u8>>, Error> {
	let file = match OpenOptions::new()
		.read(true)
		.custom_flags(O_NOFOLLOW | O_NONBLOCK)
		.open(path)
	{
		Ok(file) => file,
		Err(error) if error.kind() == ErrorKind::NotFound => return Ok(None),
		Err(error) => return Err(Error::io("opening the existing service file")(error)),
	};
	rooms_platform::storage::read_open(file, MAX_UNIT_BYTES)
		.map(Some)
		.map_err(Error::from)
}

pub(super) fn publish(directory: &LockedDirectory, path: &Path, bytes: &[u8]) -> Result<(), Error> {
	let mut nonce = [0; 12];
	rooms_platform::entropy::fill(&mut nonce).map_err(|error| Error::Entropy(error.to_string()))?;
	let name = format!(".glowcap-service-{}.tmp", rooms_application::fields::lower_hex(&nonce));
	let staged = path.with_file_name(name);
	let mut file = OpenOptions::new()
		.write(true)
		.create_new(true)
		.mode(0o600)
		.open(&staged)
		.map_err(Error::io("staging the service file"))?;
	let result = (|| -> std::io::Result<()> {
		file.write_all(bytes)?;
		file.sync_all()?;
		fs::hard_link(&staged, path)
	})();
	// best-effort: any surviving staging file is private and carries no
	// credentials or unit extension. The link result owns the outcome.
	let _ = fs::remove_file(staged);
	result.map_err(Error::io("publishing the service file"))?;
	settle(directory)
}

pub(super) fn remove(directory: &LockedDirectory, file: &Path, owns: impl Fn(&[u8]) -> bool) -> Result<bool, Error> {
	let foreign = || {
		Error::Usage(format!(
			"{} is not a generated service file for this bot",
			file.display()
		))
	};
	let Some(original) = existing(file)? else {
		settle(directory)?;
		return Ok(false);
	};
	if !owns(&original) {
		return Err(foreign());
	}
	// An editor may replace the unit while our CLI holds its advisory lock.
	// Capture its current entry under a private name before deciding its fate.
	let recovery = recovery_directory(file);
	fs::DirBuilder::new()
		.mode(0o700)
		.create(&recovery)
		.map_err(Error::io("creating the service recovery directory"))?;
	let captured = recovery.join("original");
	let result = match fs::rename(file, &captured) {
		Err(e) if e.kind() == ErrorKind::NotFound => Ok(false),
		Err(e) => Err(Error::io("capturing the service file")(e)),
		Ok(()) => {
			let validation = existing(&captured).and_then(|bytes| {
				if bytes.as_deref() == Some(original.as_slice()) {
					Ok(())
				} else {
					Err(foreign())
				}
			});
			if validation.is_err() {
				// Leave any newer replacement in place. On collision the captured
				// entry stays at the same discoverable path across invocations.
				fs::hard_link(&captured, file).map_err(|e| recovery_error(&recovery, e))?;
				settle(directory)?;
			}
			fs::remove_file(&captured).map_err(|e| recovery_error(&recovery, e))?;
			validation.map(|()| true)
		}
	};
	fs::remove_dir(&recovery).map_err(|e| recovery_error(&recovery, e))?;
	settle(directory)?;
	result
}

pub(super) fn settle(directory: &LockedDirectory) -> Result<(), Error> {
	directory
		.0
		.sync_all()
		.map_err(|error| Error::Unsettled(rooms_platform::storage::StorageError::Io(error)))
}

#[cfg(test)]
mod tests;
