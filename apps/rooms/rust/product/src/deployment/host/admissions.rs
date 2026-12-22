//! Persist the identity of mounted invitation directories across controller restarts.
use super::{Baseline, Result, operation};
use rooms_platform::storage;
use sha2::{Digest, Sha256};
use std::{
	collections::BTreeMap,
	fs,
	os::unix::fs::FileTypeExt,
	path::{Path, PathBuf},
};

// An admission directory is mounted independently. Even mounting the old path
// again after a restart must not authorize a future bot with the same key.
// Keep only the current scopes in one private file, outside those mounts.
pub(in super::super) fn directories<'a>(
	console: &Path,
	scopes: impl Iterator<Item = (&'a str, &'a str, &'a [String])>,
) -> Result<BTreeMap<String, PathBuf>> {
	let file = console.join("admissions.json");
	let previous: BTreeMap<String, String> = storage::read(&file, 16384)?
		.map(|bytes| serde_json::from_slice(&bytes))
		.transpose()?
		.unwrap_or_default();
	let epoch = storage::read(&console.join("reset-id"), 64)?;
	let mut next = BTreeMap::new();
	let mut paths = BTreeMap::new();
	for (room, manager, allowed) in scopes {
		let key = rooms_application::fields::lower_hex(&Sha256::digest(serde_json::to_vec(&(
			&epoch, room, manager, allowed,
		))?));
		let id = match previous.get(&key) {
			Some(id) => id.clone(),
			None => operation()?.chars().take(24).collect(),
		};
		paths.insert(room.to_owned(), grant_path(console, &id)?);
		next.insert(key, id);
	}
	if next != previous {
		for (key, id) in previous {
			if next.contains_key(&key) {
				continue;
			}
			let dir = grant_path(console, &id)?;
			if dir.is_symlink() {
				return Err("linked grant directory".into());
			}
			if dir.try_exists()? {
				unlink_socket(&dir.join("admit.sock"))?;
				fs::remove_dir(dir)?;
			}
		}
		super::write(&file, &serde_json::to_vec(&next)?)?;
	}
	Ok(paths)
}
fn grant_path(console: &Path, id: &str) -> Result<PathBuf> {
	if id.len() != 24 || !id.bytes().all(|c| c.is_ascii_hexdigit()) {
		return Err("invalid admission directory".into());
	}
	Ok(console.join(format!("grant-{id}")))
}
// Retire old authority before replacing the target. If the save fails or
// the process stops, a retry may require a fresh mount, never a stale grant.
pub(in super::super) fn prepare(root: &Path, cfg: &Baseline) -> Result<()> {
	let console = root.join("console");
	directories(&console, scopes(cfg))?;
	// A prior attempt may have renamed the mapping but failed to sync it.
	if console.join("admissions.json").try_exists()? {
		fs::File::open(console)?.sync_all()?;
	}
	Ok(())
}
pub(in super::super) fn scopes(cfg: &Baseline) -> impl Iterator<Item = (&str, &str, &[String])> {
	cfg.rooms
		.iter()
		.filter(|r| !r.admit.is_empty())
		.map(|r| (r.name.as_str(), r.manager.as_str(), r.admit.as_slice()))
}
pub(in super::super) fn unlink_socket(endpoint: &Path) -> Result<()> {
	match endpoint.symlink_metadata() {
		Ok(meta) if meta.file_type().is_socket() => fs::remove_file(endpoint)?,
		Ok(_) => return Err("unexpected file at admission socket".into()),
		Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
		Err(e) => return Err(e.into()),
	}
	Ok(())
}
