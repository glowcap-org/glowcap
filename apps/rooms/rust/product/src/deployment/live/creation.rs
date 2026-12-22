//! Keep a recovery key across shared-session resets. A creation interrupted
//! before adoption resumes the original session receipt. Only a proved
//! conflict permits preparing a new command against a different revision.
use super::*;
use rooms_platform::storage;
use serde::Serialize;
use std::path::PathBuf;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Creation {
	recovery: String,
	pending: Option<Pending>,
}
#[derive(Serialize, Deserialize)]
struct Pending {
	session: String,
	id: String,
	base: u64,
	args: [String; 6],
}
fn path(root: &Path, name: &str) -> PathBuf {
	root.join("baseline-rooms")
		.join(rooms_application::fields::lower_hex(name.as_bytes()))
}
pub(super) fn tracked(root: &Path, name: &str) -> Result<bool> {
	Ok(path(root, name).try_exists()?)
}
fn save(path: &Path, item: &Creation) -> Result<()> {
	host::write(path, &serde_json::to_vec(item)?)
}
fn needs_request(pending: Option<&Pending>, session: &str, modes: [&str; 3], retained: bool) -> bool {
	pending.is_none_or(|old| old.session != session || !retained && old.args[2..5] != modes)
}
pub(super) async fn open(root: &Path, w: &Space, base: u64, dir: &str, room: &Room) -> Result<Command<HostPlatform>> {
	let path = path(root, &room.name);
	storage::create_directory(path.parent().ok_or("no baseline directory")?)?;
	let mut item: Creation = match storage::read(&path, 8192)? {
		Some(bytes) => serde_json::from_slice(&bytes)?,
		None => Creation {
			recovery: format!("~{}", operation()?),
			pending: None,
		},
	};
	let session = w.durable_name().await?;
	let modes = RoomPolicy::from_preset(&room.policy).ok_or("unknown policy")?.modes();
	let mut receipt = None;
	if let Some(old) = item.pending.as_ref().filter(|old| old.session == session) {
		if old.args[0] != dir || old.args[1] != room.name || old.args[5] != item.recovery {
			return Err("room creation target changed".into());
		}
		receipt = w.recover_effect(&old.id).await?;
	}
	// A retained receipt must be settled with the exact original command.
	// Without one, never submit stale visibility or admission settings.
	if needs_request(item.pending.as_ref(), &session, modes, receipt.is_some()) {
		let [a, b, c] = modes;
		item.pending = Some(Pending {
			session,
			id: operation()?,
			base,
			args: [
				dir.into(),
				room.name.clone(),
				a.into(),
				b.into(),
				c.into(),
				item.recovery.clone(),
			],
		});
		save(&path, &item)?;
	}
	let entry = item.pending.as_ref().ok_or("missing creation")?;
	let command = w
		.prepare_command(&entry.id, entry.base, "openManagedRoom", &entry.args)
		.await?;
	let mut status = if let Some(receipt) = receipt {
		if receipt.canonical() != command.canonical() {
			return Err("creation receipt differs from the saved request".into());
		}
		receipt.status().await?
	} else {
		command.submit().await?
	};
	if matches!(status, EffectStatus::Pending) {
		status = command.receive().await?;
	}
	match status {
		EffectStatus::Committed => Ok(command),
		EffectStatus::Conflict => {
			item.pending = None;
			save(&path, &item)?;
			Err("workspace changed before creation. Run configure again.".into())
		}
		_ => Err(format!(
			"creation {} is {}. Inspect the session receipt before retrying",
			entry.id,
			status.wire()
		)
		.into()),
	}
}
pub(super) fn complete(root: &Path, name: &str) -> Result<()> {
	let path = path(root, name);
	if let Some(bytes) = storage::read(&path, 8192)? {
		let mut item: Creation = serde_json::from_slice(&bytes)?;
		if item.pending.take().is_some() {
			save(&path, &item)?;
		}
	}
	Ok(())
}

#[test]
fn an_unsent_open_request_cannot_run_under_private_approval() {
	let old = Pending {
		session: "session".into(),
		id: "first".into(),
		base: 1,
		args: ["dir", "name", "listed", "open", "open", "key"].map(str::to_owned),
	};
	let private = RoomPolicy::Private.modes();
	assert!(needs_request(Some(&old), "session", private, false));
	assert!(!needs_request(Some(&old), "session", private, true));
	assert!(!needs_request(Some(&old), "session", RoomPolicy::Open.modes(), false));
	assert!(needs_request(Some(&old), "new", private, false));
}
