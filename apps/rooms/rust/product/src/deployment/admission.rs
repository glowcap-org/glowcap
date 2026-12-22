//! A room grant is a separate Unix socket in a directory that can be mounted
//! on its own. Possession allows one operation on the host's named candidates.
//! Neither the room nor the operation is selected by the caller.
use super::*;
use sha2::{Digest, Sha256};
use std::{
	fs,
	os::unix::{
		fs::{FileTypeExt, PermissionsExt},
		net::{UnixListener, UnixStream},
	},
};

pub(super) struct Grant {
	room: String,
	allowed: Vec<String>,
	generation: String,
}
impl Grant {
	fn directory(&self, console: &Path) -> Result<String> {
		let epoch = rooms_platform::storage::read(&console.join("reset-id"), 64)?;
		let digest = Sha256::digest(serde_json::to_vec(&(&epoch, &self.room, &self.allowed))?);
		Ok(format!("grant-{}", rooms_application::fields::lower_hex(&digest[..12])))
	}
	pub fn seat(&self, bot: &str) -> Result<Step> {
		if !self.allowed.iter().any(|b| b == bot) {
			return Err("not a candidate".into());
		}
		Ok(Step::Seat(bot.into(), self.room.as_str().into()))
	}
	pub fn register<'a>(&self, root: &Path, cfg: &mut Baseline, seat: &'a Step) -> Result<Scope<'a>> {
		let Step::Seat(candidate, room_name) = seat else {
			return Err("not a seat".into());
		};
		// The socket can outlive a plan. Check the current declaration again
		// inside the deployment lock, including the principal and exact room.
		if room_name.as_ref() != self.room || cfg.generation()? != self.generation {
			return Err("admission grant changed".into());
		}
		let room = cfg
			.rooms
			.iter_mut()
			.find(|r| r.name == self.room)
			.ok_or("room unavailable")?;
		let bot = room
			.admit
			.iter()
			.find(|name| name.as_str() == candidate.as_ref() && self.allowed.contains(name))
			.ok_or("admission revoked")?;
		if !room.members.includes(bot)
			&& let intent::Members::Named(names) = &mut room.members
		{
			names.push(bot.clone());
			// The controller compiles the selected seat once after this update.
			cfg.validate()?;
			cfg.save(root)?;
		}
		Ok(Scope::Seat(candidate, room_name))
	}
}

pub(super) struct Listener {
	pub socket: UnixListener,
	pub grant: Grant,
}
impl Listener {
	pub fn accept(&self) -> Result<(UnixStream, String)> {
		transport::receive_request(self.socket.accept()?.0, 256, Duration::from_millis(250))
	}
}

pub(super) fn declarations(cfg: &Baseline, generation: &str) -> Vec<Grant> {
	cfg.rooms
		.iter()
		.filter(|room| !room.admit.is_empty())
		.map(|room| Grant {
			room: room.name.clone(),
			allowed: room.admit.clone(),
			generation: generation.to_owned(),
		})
		.collect()
}
pub(super) fn refresh(console: &Path, active: &mut Vec<Listener>, grants: Vec<Grant>) {
	let mut previous = std::mem::take(active);
	for grant in grants {
		if let Some(index) = previous
			.iter()
			.position(|l| l.grant.room == grant.room && l.grant.allowed == grant.allowed)
		{
			let mut listener = previous.swap_remove(index);
			listener.grant = grant;
			active.push(listener);
			continue;
		}
		match bind(console, &grant) {
			Ok(socket) => active.push(Listener { socket, grant }),
			Err(e) => eprintln!("Admission unavailable for {}: {e}", grant.room),
		}
	}
}
fn bind(console: &Path, grant: &Grant) -> Result<UnixListener> {
	let dir = console.join(grant.directory(console)?);
	if dir.is_symlink() {
		return Err("linked grant directory".into());
	}
	rooms_platform::storage::create_directory(&dir)?;
	fs::set_permissions(&dir, fs::Permissions::from_mode(0o711))?;
	let endpoint = dir.join("admit.sock");
	if let Ok(meta) = endpoint.symlink_metadata() {
		if !meta.file_type().is_socket() {
			return Err("unexpected file at admission socket".into());
		}
		fs::remove_file(&endpoint)?;
	}
	let socket = UnixListener::bind(&endpoint)?;
	fs::set_permissions(&endpoint, fs::Permissions::from_mode(0o622))?;
	Ok(socket)
}
pub(super) fn paths(root: &Path, grants: &[Grant]) -> Result<Value> {
	let mut paths = serde_json::Map::new();
	for grant in grants {
		paths.insert(
			grant.room.clone(),
			json!(root.join("console").join(grant.directory(&root.join("console"))?)),
		);
	}
	Ok(Value::Object(paths))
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
	fn grant_selects_one_existing_session_and_one_room() -> Result<()> {
		let root = std::env::temp_dir().join(operation()?);
		fs::create_dir(&root)?;
		let mut cfg: Baseline = serde_json::from_value(
			json!({"owner":"pat","bots":{"desk":{"state":"running","harness":"claude","permission":"safe"}},"rooms":[{"name":"work","policy":"private","admit":["desk"]},{"name":"other","policy":"private"}]}),
		)?;
		let grant = Grant {
			room: "work".into(),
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
		let selected = grant.register(&root, &mut cfg, &key)?;
		let saved = Baseline::saved(&root)?.unwrap();
		assert!(!saved.rooms[1].members.includes("desk"));
		let schedule = saved.schedule(selected)?;
		assert_eq!(
			schedule
				.layers
				.iter()
				.flatten()
				.map(|e| e.key.to_string())
				.collect::<Vec<_>>(),
			["owner", "room/work", "session/desk", "seat/desk/work"]
		);
		cfg.rooms[0].admit.clear();
		assert!(grant.register(&root, &mut cfg, &key).is_err());
		fs::remove_dir_all(root)?;
		Ok(())
	}
}
