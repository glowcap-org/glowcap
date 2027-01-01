//! Host coordination and durable controller records shared by infrastructure providers.
pub(super) mod admissions;
pub(super) mod docker;
mod managed;
pub(super) use managed::Managed;
mod registration;
pub(super) mod reset;
use super::{Fault, Result, baseline, operation};
use baseline::{Baseline, profile};
pub(crate) use registration::{MAX_TARGET, Registration, validate_target};
use rooms_platform::storage::LocalLock;
use std::{
	fs::{File, TryLockError},
	path::Path,
};

/// A missing directory can be initialized. An existing entry must be
/// a directory in its own right, including when its parent was just created.
fn directory(path: &Path) -> Result<()> {
	match path.symlink_metadata() {
		Ok(meta) if meta.is_dir() => Ok(()),
		Ok(_) => Err("expected an unlinked deployment directory".into()),
		Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
		Err(e) => Err(e.into()),
	}
}
/// The lease an attempt took, or `busy` when another holder has it.
fn leased<T>(attempt: std::result::Result<T, TryLockError>, busy: &'static str) -> Result<T> {
	attempt.map_err(|error| match error {
		TryLockError::WouldBlock => busy.into(),
		TryLockError::Error(error) => error.into(),
	})
}
pub(super) fn lock(root: &Path, maintenance: Option<&Path>) -> Result<(Option<LocalLock>, LocalLock)> {
	fn acquire(path: &Path, busy: &'static str) -> Result<LocalLock> {
		leased(LocalLock::try_acquire(File::open(path)?), busy)
	}
	let guard = maintenance
		.map(|p| acquire(p, "Host maintenance in progress"))
		.transpose()?;
	Ok((guard, acquire(root, "another configuration is in progress")?))
}
pub(super) fn retire_view(root: &Path) -> Result<()> {
	use std::fs;
	let view = root.join("console/view");
	match fs::remove_file(view.join("status.json")) {
		Ok(()) => fs::File::open(view)?.sync_all()?,
		Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
		Err(e) => return Err(e.into()),
	}
	Ok(())
}

/// The same open file description stays locked across the entire mutation.
/// Child CLI calls inherit it on stdin, including after a parent interruption.
pub(super) struct Writer<'a, Lease = File> {
	pub root: &'a Path,
	lease: Lease,
}
impl<'a> Writer<'a> {
	fn file(root: &Path) -> Result<File> {
		let path = root.join("lock");
		if path.is_symlink() {
			return Err("linked deployment lock".into());
		}
		let lease = File::options()
			.read(true)
			.write(true)
			.create(true)
			.truncate(false)
			.open(path)?;
		Ok(lease)
	}
	const BUSY: &str = "another deployment operation is active";
	/// Registration and management never pass their lease to a subprocess.
	/// Unlock explicitly on return, even if another thread just forked.
	fn local(root: &'a Path) -> Result<Writer<'a, LocalLock>> {
		let lease = leased(LocalLock::try_acquire(Self::file(root)?), Self::BUSY)?;
		Ok(Writer { root, lease })
	}
	pub fn acquire(root: &'a Path) -> Result<Self> {
		let lease = Self::file(root)?;
		leased(lease.try_lock(), Self::BUSY)?;
		Ok(Self { root, lease })
	}
}
pub(super) fn write(path: &Path, bytes: &[u8]) -> Result<()> {
	let parent = path.parent().ok_or("no parent")?;
	let name = path.file_name().and_then(|s| s.to_str()).ok_or("invalid name")?;
	rooms_platform::storage::atomic::replace_at(parent, name, [bytes])
		.map_err(|e| Fault::Foreign(format!("writing {name}: {e:?}").into()))?;
	Ok(())
}

#[cfg(test)]
mod tests {
	use super::*;
	use rooms_testing::scratch::Scratch;

	#[test]
	fn local_writes_release_the_lease_even_across_an_unrelated_fork() -> Result<()> {
		let root = Scratch::create("local-writer");
		let writer = Writer::local(&root)?;
		let inherited = writer.lease.as_ref().try_clone()?;
		assert!(Writer::acquire(&root).is_err());
		drop(writer);
		let _next = Writer::acquire(&root)?;
		drop(inherited);
		assert!(Writer::local(&root).is_err());
		Ok(())
	}

	#[test]
	fn a_child_holds_the_writer_lease_until_its_own_work_ends() -> Result<()> {
		let root = Scratch::create("writer-lease");
		let writer = Writer::acquire(&root)?;
		let inherited = writer.lease.try_clone()?;
		drop(writer);
		assert!(Writer::acquire(&root).is_err());
		drop(inherited);
		Ok(())
	}

	#[test]
	fn configuration_lease_ends_even_when_a_child_inherits_the_descriptor() -> Result<()> {
		let root = Scratch::create("configuration-lease");
		let lease = lock(&root, None)?;
		let inherited = lease.1.as_ref().try_clone()?;
		assert!(lock(&root, None).is_err());
		drop(lease);
		let _next = lock(&root, None)?;
		drop(inherited);
		assert!(lock(&root, None).is_err());
		Ok(())
	}
}
