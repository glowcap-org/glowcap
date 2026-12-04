//! File effects shared by the login service installers. A short directory
//! lock serializes our commands without adding another persistent file.
use super::Error;
use nix::libc::{O_NOFOLLOW, O_NONBLOCK};
use std::{
	fs::{self, File, OpenOptions, TryLockError},
	io::{ErrorKind, Write},
	os::unix::fs::OpenOptionsExt,
	path::Path,
};

const MAX_UNIT_BYTES: usize = 64 * 1024;

fn parent(file: &Path) -> Result<&Path, Error> {
	file.parent()
		.ok_or_else(|| Error::Usage("the service file needs a parent directory".into()))
}

pub(super) fn prepare(file: &Path, bytes: usize) -> Result<File, Error> {
	if bytes > MAX_UNIT_BYTES {
		return Err(Error::Usage(
			"the generated service file is too large. Use a shorter --path".into(),
		));
	}
	let parent = parent(file)?;
	fs::create_dir_all(parent).map_err(Error::io("creating the service directory"))?;
	let directory = File::open(parent).map_err(Error::io("opening the service directory"))?;
	lock(directory)
}

pub(super) fn lock_existing(file: &Path) -> Result<Option<File>, Error> {
	match File::open(parent(file)?) {
		Ok(directory) => lock(directory).map(Some),
		Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
		Err(error) => Err(Error::io("opening the service directory")(error)),
	}
}

fn lock(directory: File) -> Result<File, Error> {
	match directory.try_lock() {
		Ok(()) => Ok(directory),
		Err(TryLockError::WouldBlock) => Err(Error::Usage(
			"another service file operation is in progress. Try again once it finishes".into(),
		)),
		Err(TryLockError::Error(error)) => Err(Error::io("locking the service directory")(error)),
	}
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

pub(super) fn publish(directory: &File, path: &Path, bytes: &[u8]) -> Result<(), Error> {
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

pub(super) fn remove(directory: &File, file: &Path) -> Result<(), Error> {
	fs::remove_file(file).map_err(Error::io("removing the service file"))?;
	settle(directory)
}

pub(super) fn settle(directory: &File) -> Result<(), Error> {
	directory
		.sync_all()
		.map_err(|error| Error::Unsettled(rooms_platform::storage::StorageError::Io(error)))
}
