//! Host coordination and durable controller records shared by infrastructure providers.
pub(super) mod admissions;
pub(super) mod docker;
mod registration;
pub(super) mod reset;
use super::{Fault, Result, baseline, operation};
use baseline::{Baseline, profile};
pub(crate) use registration::{MAX_TARGET, Registration, validate_target};
use std::{fs::File, path::Path};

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
pub(super) fn lock(root: &Path, maintenance: Option<&Path>) -> Result<(Option<std::fs::File>, std::fs::File)> {
	let guard = maintenance
		.map(|p| -> Result<_> {
			let file = std::fs::File::open(p)?;
			file.try_lock().map_err(|_| "Host maintenance in progress")?;
			Ok(file)
		})
		.transpose()?;
	let lock = std::fs::File::open(root)?;
	lock.try_lock().map_err(|_| "another configuration is in progress")?;
	Ok((guard, lock))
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
pub(super) struct Writer<'a> {
	pub root: &'a Path,
	lease: File,
}
impl<'a> Writer<'a> {
	pub fn acquire(root: &'a Path) -> Result<Self> {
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
		lease.try_lock().map_err(|_| "another deployment operation is active")?;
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
