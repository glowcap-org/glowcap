//! Bind a review to the controller and the bytes it will install. Keep
//! fingerprints private, including those of low-entropy host settings.
use super::*;
use rooms_platform::storage;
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
const ROLE: &str = "instructions/role.md";
const COMPOSE: &str = "compose.override.yml";

fn instructions(dir: &Path) -> Result<Option<String>> {
	let path = dir.join(ROLE);
	if path.is_symlink() {
		return Err("refusing linked bot instructions".into());
	}
	rooms_product::bot_settings::instructions(&path).map_err(|_| {
		Fault::Said(format!(
			"The bot needs {ROLE} as a readable UTF-8 file of at most {} bytes.",
			rooms_product::bot_settings::MAX_INSTRUCTIONS_BYTES
		))
	})
}

fn read(root: &Path, name: &str) -> Result<Files> {
	let base = root.join("baseline");
	directory(&base)?;
	let profile = base.join(name);
	directory(&profile)?;
	directory(&profile.join("instructions"))?;
	let mut files = vec![];
	let compose = profile.join(COMPOSE);
	if compose.is_symlink() {
		return Err("member profile must be a regular file".into());
	}
	if let Some(bytes) = storage::read(&compose, 1024 * 1024)? {
		files.push((COMPOSE, bytes));
	}
	if let Some(text) = instructions(&profile)? {
		files.push((ROLE, text.into_bytes()));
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

#[derive(Default, serde::Serialize)]
pub struct Inputs {
	profiles: BTreeMap<String, [u8; 32]>,
	commits: BTreeMap<String, String>,
}
impl Inputs {
	pub async fn changes(&self, root: &Path, name: &str, spec: &profile::Bot) -> Result<Changes> {
		let member = member_path(root, name)?;
		let path = member.as_path();
		let mut updates = Vec::new();
		let nickname = spec.nickname(name);
		let mut files = compose::files(spec);
		if nickname != name || path.join("session-nick").try_exists()? {
			files.push(("session-nick", nickname.as_bytes().to_vec()));
		}
		files.extend(self.files(root, name)?);
		if !files.iter().any(|(file, _)| *file == ROLE) {
			// A restart keeps local instructions when the profile omits them.
			instructions(path)?;
		}
		for (file, bytes) in files {
			let dest = path.join(file);
			if dest.is_symlink() {
				return Err("refusing to replace a linked member file".into());
			}
			let previous = storage::read(&dest, 1024 * 1024)?;
			if file == "bot.env"
				&& let Some(bytes) = &previous
			{
				compose::check_environment(bytes)?;
			}
			if previous.as_ref() != Some(&bytes) {
				updates.push((file, bytes));
			}
		}
		let checkout = checkout::workspace(spec, root, path).await?;
		if let Some(c) = &checkout
			&& let Some(expected) = self.commits.get(&c.project)
			&& *expected != c.commit
		{
			return Err("Project changed since reset confirmation. Review the new checkout before applying.".into());
		}
		Ok(Changes { updates, checkout })
	}

	/// Reset selects the whole deployment. Ordinary changes bind only
	/// the files inspected for the selected bot, through Change::Prepare.
	pub(super) async fn for_reset(root: &Path, cfg: &Baseline) -> Result<Self> {
		let mut inputs = Self::default();
		for (name, member) in &cfg.bots {
			let Some(bot) = member.running() else { continue };
			inputs.profiles.insert(name.clone(), fingerprint(&read(root, name)?));
			if let Some(c) = checkout::checkout(bot, root).await?
				&& let Some(previous) = inputs.commits.insert(c.project, c.commit.clone())
				&& previous != c.commit
			{
				return Err("Project changed during reset review".into());
			}
		}
		Ok(inputs)
	}
	fn files(&self, root: &Path, name: &str) -> Result<Files> {
		let files = read(root, name)?;
		if let Some(approved) = self.profiles.get(name)
			&& approved != &fingerprint(&files)
		{
			return Err("member profile changed during review".into());
		}
		Ok(files)
	}
}

fn member_path(root: &Path, name: &str) -> Result<PathBuf> {
	let bots = root.join("bots");
	directory(&bots)?;
	let path = bots.join(name);
	directory(&path)?;
	directory(&path.join("instructions"))?;
	Ok(path)
}
/// Only this type owns the bytes. A review retains names and fingerprints.
pub struct Changes {
	updates: Files,
	checkout: Option<checkout::Checkout>,
}
impl Preparation for Changes {
	fn any(&self) -> bool {
		self.checkout.is_some() || !self.updates.is_empty()
	}
	fn fingerprint(&self) -> [u8; 32] {
		fingerprint(&self.updates)
	}
	fn files(&self) -> Vec<&'static str> {
		self.updates.iter().map(|(file, _)| *file).collect()
	}
	fn project(&self) -> Option<(String, String)> {
		self.checkout.as_ref().map(|c| (c.project.clone(), c.commit.clone()))
	}
	async fn install(self, writer: &Writer<'_>, name: &str) -> Result<()> {
		let path = member_path(writer.root, name)?;
		if let Some(checkout) = self.checkout {
			checkout.install(&path).await?;
		}
		for (file, bytes) in self.updates {
			write(&path.join(file), &bytes)?
		}
		Ok(())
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

	#[tokio::test]
	async fn check_the_role_that_will_survive_the_restart() -> Result<()> {
		use rooms_product::bot_settings::MAX_INSTRUCTIONS_BYTES;
		let cfg: Baseline = serde_json::from_value(
			json!({"owner":"pat","bots":{"desk":{"state":"running","harness":"pi","permission":"full"}}}),
		)?;
		let spec = cfg.bots["desk"].running().unwrap();
		let root = std::env::temp_dir().join(operation()?);
		let local = root.join("bots/desk").join(ROLE);
		let source = root.join("baseline/desk").join(ROLE);
		for file in [&local, &source] {
			std::fs::create_dir_all(file.parent().unwrap())?;
		}
		let inputs = Inputs::default();
		std::fs::write(&local, [0xff])?;
		assert!(inputs.changes(&root, "desk", spec).await.is_err());
		Inputs::for_reset(&root, &cfg).await?;
		for bytes in [vec![0xff], vec![b'a'; MAX_INSTRUCTIONS_BYTES + 1]] {
			std::fs::write(&source, bytes)?;
			assert!(inputs.changes(&root, "desk", spec).await.is_err());
			assert!(Inputs::for_reset(&root, &cfg).await.is_err());
		}
		std::fs::write(&source, vec![b'a'; MAX_INSTRUCTIONS_BYTES])?;
		assert!(inputs.changes(&root, "desk", spec).await?.files().contains(&ROLE));
		Inputs::for_reset(&root, &cfg).await?;
		std::fs::remove_dir_all(root)?;
		Ok(())
	}

	#[tokio::test]
	async fn room_repair_does_not_open_sibling_profiles_but_reset_checks_every_profile() -> Result<()> {
		let cfg: Baseline = serde_json::from_value(
			json!({"owner":"pat","bots":{"desk":{"state":"running","harness":"pi","permission":"full"}}}),
		)?;
		let root = std::env::temp_dir().join(operation()?);
		let path = root.join("baseline/desk");
		std::fs::create_dir_all(&path)?;
		std::os::unix::fs::symlink("missing", path.join("compose.override.yml"))?;
		let scoped = Inputs::default();
		assert!(scoped.files(&root, "desk").is_err());
		assert!(Inputs::for_reset(&root, &cfg).await.is_err());
		std::fs::remove_file(path.join("compose.override.yml"))?;
		std::os::unix::fs::symlink(&root, path.join("instructions"))?;
		assert!(scoped.files(&root, "desk").is_err());
		std::fs::remove_dir_all(root)?;
		Ok(())
	}
}
