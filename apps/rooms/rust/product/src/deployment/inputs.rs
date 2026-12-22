//! Bind a review to the controller and the bytes it will install. Keep
//! fingerprints private, including those of low-entropy host settings.
use super::*;
use sha2::{Digest, Sha256};
use std::{collections::BTreeMap, io::Read};

fn implementation() -> Result<[u8; 32]> {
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
pub(super) fn fingerprint(files: &Files) -> [u8; 32] {
	let mut hash = Sha256::new();
	for (name, bytes) in files {
		hash.update(name);
		hash.update(Sha256::digest(bytes));
	}
	hash.finalize().into()
}

pub(super) struct Inputs {
	pub version: [u8; 32],
	profiles: BTreeMap<String, [u8; 32]>,
	pub commits: BTreeMap<String, String>,
}
impl Inputs {
	pub fn capture(root: &Path, cfg: &Baseline, generation: &str, reset: bool) -> Result<Self> {
		let mut hash = Sha256::new();
		hash.update(generation.as_bytes());
		let mut profiles = BTreeMap::new();
		if reset {
			// Only reset confirmations cross controller lifetimes. Operator
			// approvals require the exact offer still held by this process.
			hash.update(implementation()?);
			for (name, member) in &cfg.bots {
				if member.running().is_none() {
					continue;
				}
				let digest = fingerprint(&read(root, name)?);
				hash.update(digest);
				profiles.insert(name.clone(), digest);
			}
		}
		let version = hash.finalize().into();
		Ok(Self {
			version,
			profiles,
			commits: BTreeMap::new(),
		})
	}
	pub fn files(&self, root: &Path, name: &str) -> Result<Files> {
		let files = read(root, name)?;
		if let Some(approved) = self.profiles.get(name)
			&& approved != &fingerprint(&files)
		{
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

	#[test]
	fn room_repair_does_not_open_sibling_profiles_but_reset_checks_every_profile() -> Result<()> {
		let cfg: Baseline = serde_json::from_value(
			json!({"owner":"pat","bots":{"desk":{"state":"running","harness":"pi","permission":"full"}}}),
		)?;
		let root = std::env::temp_dir().join(operation()?);
		let path = root.join("baseline/desk");
		std::fs::create_dir_all(&path)?;
		std::os::unix::fs::symlink("missing", path.join("compose.override.yml"))?;
		let scoped = Inputs::capture(&root, &cfg, "generation", false)?;
		assert!(scoped.files(&root, "desk").is_err());
		assert!(Inputs::capture(&root, &cfg, "generation", true).is_err());
		std::fs::remove_dir_all(root)?;
		Ok(())
	}
}
