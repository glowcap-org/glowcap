//! A project directory changes location once. A retry recognizes the same
//! directory on either side of the rename, including a home already returned.
use super::*;
use crate::deployment::baseline;
use std::os::unix::fs::MetadataExt;

#[derive(Deserialize, serde::Serialize, PartialEq, Eq)]
pub(super) struct Identity {
	device: u64,
	inode: u64,
}
fn identify(path: &Path) -> Result<Option<Identity>> {
	match fs::symlink_metadata(path) {
		Ok(m) if m.is_dir() => Ok(Some(Identity {
			device: m.dev(),
			inode: m.ino(),
		})),
		Ok(_) => Err("expected an unlinked directory for reset".into()),
		Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
		Err(e) => Err(e.into()),
	}
}

#[derive(Deserialize, serde::Serialize)]
pub(super) struct Member {
	project: String,
	identity: Identity,
}

const PRIVATE_FILES: &[&str] = &[
	"bot-link",
	"admin-access",
	"admin-delete",
	"admin-assignment",
	"admin-state",
	"admin-inbox",
	"project-id",
];
fn active_home(root: &Path, key: &str) -> Result<Option<Identity>> {
	let member = root.join("bots").join(key);
	directory(&member)?;
	identify(&member.join("agent-home"))
}

impl Receipt {
	pub fn plan(&mut self, root: &Path, cfg: &Baseline, projects: &[Project]) -> Result<()> {
		directory(&root.join("bots"))?;
		let retained = root.join("retained");
		let device = match identify(&retained)? {
			Some(dir) => dir.device,
			None => fs::metadata(root)?.dev(),
		};
		let mut active = BTreeSet::new();
		for p in projects.iter().filter(|p| p.key != "@base") {
			let path = root.join("bots").join(&p.key);
			let identity = identify(&path)?.ok_or("missing bot directory")?;
			let home = identify(&path.join("agent-home"))?;
			if identity.device != device || home.as_ref().is_some_and(|h| h.device != device) {
				return Err("member and sign-in directories must be on the same filesystem as retained".into());
			}
			let member = self.members.entry(p.key.clone()).or_insert_with(|| Member {
				project: p.project.clone(),
				identity,
			});
			if member.project != p.project || !active.insert(&p.key) {
				return Err("bot project changed during reset".into());
			}
		}
		// An agent home can be provisioned before a project exists. Reuse is
		// authorized by a running key, never by a display name or archive scan.
		self.homes
			.retain(|key, _| cfg.bots.get(key).and_then(baseline::Member::running).is_some());
		for (key, spec) in &cfg.bots {
			if spec.running().is_none() {
				continue;
			}
			// Once archived, a member can return only the home already
			// recorded before the move. Never adopt a new one on retry.
			if self.members.contains_key(key) && !active.contains(key) {
				continue;
			}
			if !self.homes.contains_key(key)
				&& let Some(found) = active_home(root, key)?
			{
				self.homes.insert(key.clone(), found);
			}
		}
		for (key, member) in &self.members {
			let (source, dest) = member.paths(root, key, self.homes.get(key))?;
			let moving = active.contains(key);
			if moving == dest.try_exists()? {
				return Err(format!("the retained project for {key} changed during reset").into());
			}
			for file in PRIVATE_FILES {
				let path = (if moving { &source } else { &dest }).join(file);
				if path.is_symlink() || path.try_exists()? && !path.is_file() {
					return Err(format!("inspect unexpected {file} for {key} before reset").into());
				}
			}
		}
		self.check_homes(root, false)
	}
	fn check_homes(&self, root: &Path, finished: bool) -> Result<()> {
		for (key, expected) in &self.homes {
			if !finished && self.members.contains_key(key) {
				continue;
			}
			if active_home(root, key)?.as_ref() != Some(expected) {
				return Err(format!("agent home changed for {key}").into());
			}
		}
		Ok(())
	}
	pub fn archive(&self, root: &Path) -> Result<()> {
		directory(&root.join("bots"))?;
		directory(&root.join("retained"))?;
		for (key, member) in &self.members {
			member.apply(root, key, self.homes.get(key))?;
		}
		self.check_homes(root, true)
	}
}
impl Member {
	fn paths(&self, root: &Path, key: &str, home: Option<&Identity>) -> Result<(PathBuf, PathBuf)> {
		for part in [key, self.project.as_str()] {
			if Path::new(part).file_name() != Some(std::ffi::OsStr::new(part)) {
				return Err("invalid member in reset receipt".into());
			}
		}
		let active = root.join("bots").join(key);
		let dest = root.join("retained").join(&self.project);
		let old = identify(&active)?;
		let archived = identify(&dest)?;
		if archived.as_ref().or(old.as_ref()) != Some(&self.identity) {
			return Err(format!("project directory changed for {key}").into());
		}
		// Once archived, the only valid active directory is the one
		// created to return this exact home. A retry may find it empty.
		if archived.is_some() && old.is_some() {
			for entry in fs::read_dir(&active)? {
				if home.is_none() || entry?.file_name() != "agent-home" {
					return Err(
						"A different member occupies the sign-in directory. Check the retained project before retrying"
							.into(),
					);
				}
			}
		}
		if let Some(expected) = home {
			let a = identify(&active.join("agent-home"))?;
			let b = identify(&dest.join("agent-home"))?;
			if a.is_some() && b.is_some() || a.as_ref().or(b.as_ref()) != Some(expected) {
				return Err(format!("agent home changed or duplicated for {key}").into());
			}
		}
		Ok((active, dest))
	}
	fn apply(&self, root: &Path, key: &str, home: Option<&Identity>) -> Result<()> {
		let (active, dest) = self.paths(root, key, home)?;
		if !dest.try_exists()? {
			let retained = root.join("retained");
			storage::create_directory(&retained)?;
			fs::rename(&active, &dest)?;
		}
		// A retry may follow a rename whose directory sync failed.
		fs::File::open(root.join("retained"))?.sync_all()?;
		fs::File::open(root.join("bots"))?.sync_all()?;
		for file in PRIVATE_FILES {
			let path = dest.join(file);
			if path.try_exists()? {
				fs::remove_file(path)?
			}
		}
		if home.is_some() {
			if dest.join("agent-home").try_exists()? {
				storage::create_directory(&active)?;
				fs::rename(dest.join("agent-home"), active.join("agent-home"))?;
			}
			fs::File::open(active)?.sync_all()?;
		}
		fs::File::open(dest)?.sync_all()?;
		Ok(())
	}
}
