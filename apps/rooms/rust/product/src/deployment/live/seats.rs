//! Local retirement clears the selected seat before the server answers.
//! Keep the exact request until the upstream goodbye is acknowledged.
use super::*;
use rooms_application::content::session::custody::RoomSeat;
use rooms_platform::storage;
use serde::Serialize;
use std::{collections::BTreeSet, fs};

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub(in crate::deployment) struct Seat {
	pub name: String,
	session: String,
	conversation: String,
	key: FieldKey<RoomSeat>,
	identity: String,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Pending {
	seat: Seat,
	id: String,
	base: u64,
}

const LIMIT: usize = 32 * 1024;

fn read(path: &Path) -> Result<Option<Pending>> {
	if path.is_symlink() {
		return Err("Refusing a linked membership receipt.".into());
	}
	Ok(storage::read(path, LIMIT)?
		.as_deref()
		.map(serde_json::from_slice)
		.transpose()?)
}

pub(super) fn pending(path: &Path, session: &str) -> Result<Option<(Seat, String, u64)>> {
	let Some(item) = read(path)? else { return Ok(None) };
	if item.seat.session != session {
		return Err("The interrupted departure belongs to another session. Check the original member.".into());
	}
	Ok(Some((item.seat, item.id, item.base)))
}

fn clear(path: &Path) -> Result<()> {
	fs::remove_file(path)?;
	fs::File::open(path.parent().ok_or("Missing journal directory.")?)?.sync_all()?;
	Ok(())
}

fn selected(intent: &Intent, only: Option<FieldKey<RoomSeat>>) -> Result<Vec<&workspace::Room>> {
	let mut seen = BTreeSet::new();
	let mut rooms = Vec::new();
	for row in intent.conversations.as_slice() {
		let Conversation::Room(room) = row else { continue };
		if only.is_some() && room.seat != only {
			continue;
		}
		if room.control.is_some() {
			return Err("Transfer room management and release the bot’s manager access before removal.".into());
		}
		if let Some(key) = room.seat {
			// One goodbye retires every alias of this exact selection.
			if seen.insert((key.slot(), key.generation())) {
				rooms.push(room.as_ref());
			}
		} else if room.reconnect == workspace::Reconnect::Requested {
			return Err("A room is still reconnecting. Wait for membership to settle before removal.".into());
		}
	}
	Ok(rooms)
}

pub(in crate::deployment) async fn inventory(w: &Space) -> Result<Vec<Seat>> {
	let snap = w.snapshot().await?;
	let session = w.durable_name().await?;
	let mut seats = Vec::new();
	for room in selected(&snap.intent, None)? {
		let key = room.seat.ok_or("Missing room seat.")?;
		seats.push(Seat {
			name: room.name.text().as_str().ok_or("Invalid room name.")?.into(),
			conversation: room.id.text().as_str().ok_or("Invalid conversation.")?.into(),
			session: session.clone(),
			key,
			identity: w.room_management_identity(Coordinate::new(Role::RoomSeat, key)).await?,
		});
	}
	Ok(seats)
}

async fn checked_revision(w: &Space, seat: &Seat) -> Result<u64> {
	let snap = w.snapshot().await?;
	let matching = selected(&snap.intent, Some(seat.key))?.iter().any(|row| {
		row.id.text().as_str() == Some(seat.conversation.as_str())
			&& row.name.text().as_str() == Some(seat.name.as_str())
			&& row.seat == Some(seat.key)
	});
	let target = Coordinate::new(Role::RoomSeat, seat.key);
	if !matching || w.room_management_identity(target).await? != seat.identity {
		return Err("The original seat cannot be verified. Inspect the membership before removal.".into());
	}
	Ok(snap.revision)
}

pub(in crate::deployment) async fn release(
	w: &Space,
	seat: &Seat,
	journal: &Path,
	expected: Option<(&str, u64)>,
) -> Result<()> {
	if w.durable_name().await? != seat.session {
		return Err("The bot session changed. Check the original session before proceeding.".into());
	}
	let saved = read(journal)?;
	if saved.as_ref().map(|item| (item.id.as_str(), item.base)) != expected {
		return Err("The departure receipt changed. Preview release again.".into());
	}
	let (item, receipt) = if let Some(item) = saved {
		if item.seat != *seat {
			return Err("Finish the previous membership retirement first.".into());
		}
		let receipt = w.recover_effect(&item.id).await?;
		if receipt.is_none() {
			// An interruption between writing the request and submitting it
			// permits only the original command against its original revision.
			checked_revision(w, seat).await?;
		}
		(item, receipt)
	} else {
		let item = Pending {
			seat: seat.clone(),
			id: operation()?,
			base: checked_revision(w, seat).await?,
		};
		let bytes = serde_json::to_vec(&item)?;
		if bytes.len() > LIMIT {
			return Err("The membership receipt exceeds its storage limit.".into());
		}
		host::write(journal, &bytes)?;
		(item, None)
	};
	let args = [seat.conversation.clone(), serde_json::to_string(&seat.key)?];
	let command = w
		.prepare_command(&item.id, item.base, "retireRoomMembership", &args)
		.await?;
	match settle(&command, receipt).await? {
		EffectStatus::Committed => {
			let snap = w.snapshot().await?;
			if !selected(&snap.intent, Some(seat.key))?.is_empty() {
				return Err("The session still holds the retired seat.".into());
			}
			// A departure returns an acknowledgment with no retained fields.
			// Its terminal receipt is already evictable.
			clear(journal)
		}
		EffectStatus::Conflict => {
			clear(journal)?;
			Err("The session changed. Preview removal again.".into())
		}
		status => Err(format!(
			"Membership retirement {} is {}. Inspect its session receipt before removal.",
			item.id,
			status.wire()
		)
		.into()),
	}
}

#[test]
fn a_shared_seat_needs_one_goodbye_but_every_alias_must_be_safe_to_retire() -> Result<()> {
	let mut intent = Intent::empty();
	let mut room = workspace::Room::invited(
		serde_json::from_value(json!("one"))?,
		serde_json::from_value(json!("home"))?,
		serde_json::from_value(json!("desk"))?,
		key()?,
		None,
	);
	room.seat = Some(key()?);
	for id in ["one", "two"] {
		room.id = serde_json::from_value(json!(id))?;
		intent
			.conversations
			.try_push(Conversation::Room(Box::new(room.clone())))
			.map_err(|_| "workspace full")?;
	}
	assert_eq!(selected(&intent, None)?.len(), 1);
	let original = room.seat;
	room.id = serde_json::from_value(json!("other"))?;
	room.seat = Some(key()?);
	room.control = Some(key()?);
	intent
		.conversations
		.try_push(Conversation::Room(Box::new(room.clone())))
		.map_err(|_| "workspace full")?;
	assert!(selected(&intent, None).is_err());
	assert_eq!(selected(&intent, original)?.len(), 1);
	room.seat = original;
	room.id = serde_json::from_value(json!("manager"))?;
	room.control = Some(key()?);
	intent
		.conversations
		.try_push(Conversation::Room(Box::new(room)))
		.map_err(|_| "workspace full")?;
	assert!(selected(&intent, original).is_err());
	Ok(())
}
