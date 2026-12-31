//! A room grant is a separate Unix socket in a directory that can be mounted
//! on its own. Possession allows one operation on the host's named candidates.
//! Neither the room nor the operation is selected by the caller.
use super::*;
#[cfg(test)]
use host::admissions::prepare;
use host::admissions::{directories, scopes, unlink_socket};
use std::{
	collections::BTreeMap,
	fs,
	os::unix::{
		fs::PermissionsExt,
		net::{UnixListener, UnixStream},
	},
};

#[cfg_attr(test, derive(Clone))]
pub(super) struct Grant {
	room: String,
	manager: String,
	allowed: Vec<String>,
	generation: String,
}
impl Grant {
	pub fn seat(&self, bot: &str) -> Result<Step> {
		if !self.allowed.iter().any(|b| b == bot) {
			return Err("not a candidate".into());
		}
		Ok(Step::Seat(bot.into(), self.room.as_str().into()))
	}
	pub fn register(&self, root: &Path, cfg: &mut Baseline, seat: &Step) -> Result<Scope> {
		let Step::Seat(candidate, room_name) = seat else {
			return Err("not a seat".into());
		};
		// The socket can outlive a plan. Check the current declaration again
		// inside the deployment lock, including the principal and exact room.
		if room_name.as_ref() != self.room || cfg.generation()? != self.generation {
			return Err("admission grant changed".into());
		}
		let room = cfg.room(&self.room)?;
		let bot = candidate.as_ref();
		if !room.admit.iter().any(|name| name == bot) || !self.allowed.iter().any(|name| name == bot) {
			return Err("admission revoked".into());
		}
		if !room.members.includes(bot, Some(cfg.bot(bot)?.spec)) {
			cfg.room_mut(&self.room)?.members.insert(bot)?;
			// The controller compiles the selected seat once after this update.
			cfg.save(root)?;
		}
		Ok(Scope::One(seat.clone()))
	}
}

fn issued(console: &Path, grants: &[Grant]) -> Result<BTreeMap<String, PathBuf>> {
	if grants.is_empty() {
		return Ok(BTreeMap::new());
	}
	directories(
		console,
		grants
			.iter()
			.map(|g| (g.room.as_str(), g.manager.as_str(), g.allowed.as_slice())),
	)
}
pub(super) struct Listener {
	directory: PathBuf,
	pub socket: UnixListener,
	pub grant: Grant,
}
impl Listener {
	pub fn accept(&self) -> Result<(UnixStream, String)> {
		transport::receive_request(self.socket.accept()?.0, 256, Duration::from_millis(250))
	}
}

pub(super) fn declarations(cfg: &Baseline, generation: &str) -> Vec<Grant> {
	scopes(cfg)
		.map(|(name, manager, allowed)| Grant {
			manager: manager.into(),
			room: name.to_owned(),
			allowed: allowed.to_owned(),
			generation: generation.to_owned(),
		})
		.collect()
}
pub(super) fn refresh(console: &Path, active: &mut Vec<Listener>, grants: Vec<Grant>) {
	let mut previous = std::mem::take(active);
	let paths = match issued(console, &grants) {
		Ok(paths) => paths,
		Err(e) => {
			eprintln!("Admission unavailable: {e}");
			return;
		}
	};
	for grant in grants {
		let dir = &paths[&grant.room];
		if let Some(index) = previous.iter().position(|l| &l.directory == dir) {
			let mut listener = previous.swap_remove(index);
			listener.grant = grant;
			active.push(listener);
			continue;
		}
		match bind(dir) {
			Ok(socket) => active.push(Listener {
				socket,
				grant,
				directory: dir.clone(),
			}),
			Err(e) => eprintln!("Admission unavailable for {}: {e}", grant.room),
		}
	}
}
fn bind(dir: &Path) -> Result<UnixListener> {
	if dir.is_symlink() {
		return Err("linked grant directory".into());
	}
	rooms_platform::storage::create_directory(dir)?;
	fs::set_permissions(dir, fs::Permissions::from_mode(0o711))?;
	let endpoint = dir.join("admit.sock");
	unlink_socket(&endpoint)?;
	let socket = UnixListener::bind(&endpoint)?;
	fs::set_permissions(&endpoint, fs::Permissions::from_mode(0o622))?;
	Ok(socket)
}
pub(super) fn paths(root: &Path, grants: &[Grant]) -> Result<Value> {
	Ok(json!(issued(&root.join("console"), grants)?))
}
pub(super) fn request(dir: &Path, bot: &str) -> Result<Value> {
	transport::send(&dir.join("admit.sock"), &bot)
}
pub(super) fn receipt(response: &Value) -> Value {
	let ok = response["converged"] == true;
	json!({"ok":ok,"summary":if ok{"Membership verified."}else{"Membership unconfirmed. Ask the host to check the room and bot session."}})
}

#[cfg(test)]
mod tests {
	use super::*;
	#[test]
	fn withdrawn_candidates_cannot_reopen_a_mounted_directory() -> Result<()> {
		let root = std::env::temp_dir().join(operation()?);
		let console = root.join("console");
		fs::create_dir_all(&console)?;
		let mut cfg: Baseline = serde_json::from_value(json!({
		 "owner":"pat",
		 "bots":{"desk":{"state":"running","harness":"claude","permission":"safe"}},
		 "rooms":[{"name":"work","policy":"private","admit":["desk"]},{"name":"other","policy":"private","admit":["desk"]}]
		}))?;
		let mut active = vec![];
		let publish = |cfg: &Baseline, active: &mut Vec<Listener>| -> Result<_> {
			let grants = declarations(cfg, &cfg.generation()?);
			refresh(&console, active, grants);
			assert_eq!(active.len(), 2);
			paths(&root, &declarations(cfg, &cfg.generation()?))
		};
		let first = publish(&cfg, &mut active)?;
		let old = Path::new(first["work"].as_str().unwrap());
		assert!(old.join("admit.sock").exists());
		cfg.owner = "lee".into();
		prepare(&root, &cfg)?;
		assert_eq!(first, publish(&cfg, &mut active)?);
		// Two registrations with no intervening survey or restart.
		cfg.room_mut("work")?.admit.clear();
		prepare(&root, &cfg)?;
		assert!(!old.exists());
		cfg.room_mut("work")?.admit.push("desk".into());
		prepare(&root, &cfg)?;
		let fresh = publish(&cfg, &mut active)?;
		assert_ne!(fresh["work"], first["work"]);
		assert_eq!(fresh["other"], first["other"]);
		assert!(UnixStream::connect(old.join("admit.sock")).is_err());
		drop(active);
		assert_eq!(fresh, publish(&cfg, &mut vec![])?);
		fs::remove_file(console.join("admissions.json"))?;
		let before = publish(&cfg, &mut vec![])?;
		assert_ne!(fresh, before);
		cfg.bots.insert("manager".into(), cfg.bots["desk"].clone());
		cfg.room_mut("work")?.manager = "manager".into();
		prepare(&root, &cfg)?;
		let after = publish(&cfg, &mut vec![])?;
		assert_ne!(before["work"], after["work"]);
		assert_eq!(before["other"], after["other"]);
		fs::remove_dir_all(root)?;
		Ok(())
	}

	#[test]
	fn grant_selects_one_existing_session_and_one_room() -> Result<()> {
		let root = std::env::temp_dir().join(operation()?);
		fs::create_dir(&root)?;
		let mut cfg: Baseline = serde_json::from_value(json!({"owner":"pat","bots":{
                "desk":{"state":"running","harness":"claude","permission":"safe"},
                "writer":{"state":"running","harness":"claude","permission":"safe"}
            },"rooms":[{"name":"work","policy":"private","admit":["desk"],"members":["writer"]},{"name":"other","policy":"private"}]}))?;
		let grant = Grant {
			room: "work".into(),
			manager: baseline::SHARED.into(),
			allowed: vec!["desk".into()],
			generation: cfg.generation()?,
		};
		assert!(grant.seat("another").is_err());
		assert!(
			grant
				.register(&root, &mut cfg, &Step::Seat("desk".into(), "other".into()))
				.is_err()
		);
		assert!(grant.register(&root, &mut cfg, &Step::Agent("desk".into())).is_err());
		let key = grant.seat("desk")?;
		// A grant must not pin a bot that only belongs while its profile matches.
		let mut covered = cfg.clone();
		covered.room_mut("work")?.members = serde_json::from_value(json!([{"kind":"bot","harness":"claude"}]))?;
		let matching = Grant {
			generation: covered.generation()?,
			..grant.clone()
		};
		matching.register(&root, &mut covered, &key)?;
		assert_eq!(covered.generation()?, matching.generation);
		assert!(Baseline::saved(&root)?.is_none());

		let selected = grant.register(&root, &mut cfg, &key)?;
		let saved = Baseline::saved(&root)?.unwrap();
		assert!(
			!saved
				.room("other")?
				.members
				.includes("desk", Some(cfg.bot("desk")?.spec))
		);
		assert_eq!(saved.generation()?, cfg.generation()?);
		assert_eq!(
			serde_json::to_value(&saved.room("work")?.members)?,
			json!(["desk", "writer"])
		);
		let schedule = saved.schedule(&selected)?;
		assert_eq!(
			schedule.steps.iter().map(|e| e.to_string()).collect::<Vec<_>>(),
			["owner", "session/desk", "room/work", "seat/desk/work"]
		);
		cfg.room_mut("work")?.admit.clear();
		assert!(grant.register(&root, &mut cfg, &key).is_err());
		fs::remove_dir_all(root)?;
		Ok(())
	}
}
