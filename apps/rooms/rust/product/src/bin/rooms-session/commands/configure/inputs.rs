//! Bind a review to the controller and the bytes it will install. Keep
//! fingerprints private, including those of low-entropy host settings.
use super::*;
use sha2::{Digest, Sha256};
use std::{collections::BTreeMap, io::Read};

pub(super) fn implementation() -> Result<[u8; 32]> {
	let mut hash = Sha256::new();
	let mut buffer = vec![0; 65536];
	#[cfg(target_os = "linux")]
	let mut file = std::fs::File::open("/proc/self/exe")?;
	#[cfg(not(target_os = "linux"))]
	let mut file = std::fs::File::open(std::env::current_exe()?)?;
	loop {
		let n = file.read(&mut buffer)?;
		if n == 0 {
			return Ok(hash.finalize().into());
		}
		hash.update(&buffer[..n]);
	}
}

type Files = Vec<(&'static str, Vec<u8>)>;
fn read(root: &Path, name: &str) -> Result<Files> {
	let profile = root.join("baseline").join(name);
	let mut files = vec![];
	for file in ["compose.override.yml", "instructions/role.md"] {
		let source = profile.join(file);
		if source.is_symlink() {
			return Err("member profile must be a regular file".into());
		}
		if let Some(bytes) = rooms_platform::storage::read(&source, 1024 * 1024)? {
			files.push((file, bytes));
		}
	}
	Ok(files)
}
fn fingerprint(files: &Files) -> [u8; 32] {
	let mut hash = Sha256::new();
	for (name, bytes) in files {
		hash.update(name);
		hash.update(Sha256::digest(bytes));
	}
	hash.finalize().into()
}

pub(super) struct Inputs {
	pub version: String,
	profiles: BTreeMap<String, [u8; 32]>,
}
impl Inputs {
	pub fn capture(root: &Path, cfg: &Baseline, binary: &[u8; 32]) -> Result<Self> {
		let mut hash = Sha256::new();
		hash.update(binary);
		hash.update(Sha256::digest(serde_json::to_vec(cfg)?));
		let mut profiles = BTreeMap::new();
		for name in cfg.bots.keys() {
			let digest = fingerprint(&read(root, name)?);
			hash.update(digest);
			profiles.insert(name.clone(), digest);
		}
		use std::fmt::Write;
		let mut version = String::with_capacity(64);
		for byte in hash.finalize() {
			write!(version, "{byte:02x}")?;
		}
		Ok(Self { version, profiles })
	}
	pub fn files(&self, root: &Path, name: &str) -> Result<Files> {
		let files = read(root, name)?;
		if self.profiles.get(name) != Some(&fingerprint(&files)) {
			return Err("member profile changed during review".into());
		}
		Ok(files)
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	#[test]
	fn filenames_are_not_an_approval() {
		let file = "compose.override.yml";
		assert_ne!(fingerprint(&vec![(file, vec![1])]), fingerprint(&vec![(file, vec![2])]));
		assert_ne!(fingerprint(&vec![]), fingerprint(&vec![(file, vec![])]));
	}
}
