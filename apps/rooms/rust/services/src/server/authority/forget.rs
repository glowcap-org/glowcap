//! Deleting a room this server keeps: its links, its record and its messages
//! go together. An operator asks for it by name, and an empty private room
//! nobody came back to in time is deleted without being asked.
use super::super::{
	history,
	notice::Notice,
	rooms,
	state::{Shared, State},
};
use rooms_application::{room::authority::Kind, server::rooms::RoomKey};
use std::{cell::Cell, rc::Rc};

pub(in crate::server) const ROOM_REMOVED: &str = "room-retired: An operator removed this room.";
const ROOM_EXPIRED: &str = "room-retired: This private room was deleted because nobody was in it.";
/// What the operator reads beside a deletion that failed.
const EXPIRING: &str = "deleting an empty private room";

/// The one room `name` files its records under. A public room can be named like
/// a private room's key, and records under that text do not say which of the
/// two they belong to, so forgetting either is refused.
pub(in crate::server) fn forgotten_key(state: &State, name: &str) -> Result<RoomKey, String> {
	let durable = rooms::durable_key(name);
	let public = RoomKey::public(name);
	if public == durable || state.rooms.face_by_key(&public).is_none() {
		return Ok(durable);
	}
	if state.authority.owned_name(name).is_some() || state.rooms.face_by_key(&durable).is_some() {
		return Err("Two rooms share this name, so forgetting one could erase the other.".into());
	}
	Ok(public)
}

/// Take down everything live and published of the room `name`, once its
/// record is gone. Anyone in it hears `why`.
pub(in crate::server) fn retire_forgotten(name: String, why: &'static str) -> impl FnOnce(&mut State, &RoomKey) {
	move |state, key| {
		let now = state.now();
		let effects = state.rooms.erase_room(key, why, now);
		state.apply_rooms(effects);
		for kind in [Kind::Room, Kind::Steward, Kind::Manager] {
			if let Some(token) = state.unpublish(kind, &name) {
				state.authority_ended(&name, kind, &token);
			}
		}
	}
}

/// Delete every empty private room whose wait has run out, one after another.
/// One that could not be deleted waits again, and the operator reads why.
pub(in crate::server) async fn expire(shared: Shared) {
	let due = {
		let state = shared.borrow();
		state.rooms.vacated(state.now())
	};
	for key in due {
		if let Err(reason) = expire_room(&shared, &key).await {
			let mut state = shared.borrow_mut();
			let now = state.now();
			state.rooms.wait_again(&key, now);
			state.report(Notice::Trouble {
				source: EXPIRING.into(),
				reason,
			});
		}
	}
}

async fn expire_room(shared: &Shared, key: &RoomKey) -> Result<(), String> {
	let name = key.as_str().to_owned();
	let retire = retire_forgotten(name.clone(), ROOM_EXPIRED);
	let returned = Rc::new(Cell::new(false));
	let saved = {
		let mut state = shared.borrow_mut();
		if !due(&state, key) {
			return Ok(());
		}
		// A private room nobody made a link or said anything in left nothing
		// on disk, so nothing is written to delete it.
		let kept = state
			.authority
			.with_room_forgotten(&name)
			.map_err(|refusal| refusal.reason())?;
		if kept.is_none() && !state.rooms.holds_history(key) {
			retire(&mut state, key);
			state.changed();
			return Ok(());
		}
		let reserved = history::reserve_worker(&state)?;
		let (room, noticed) = (key.clone(), returned.clone());
		super::queue::request_forget(
			&state,
			EXPIRING,
			reserved,
			move |state| {
				if !due(state, &room) {
					noticed.set(true);
					return Err("somebody came back".into());
				}
				Ok((state.authority.with_room_forgotten(&name)?, room))
			},
			retire,
		)
	};
	match saved.await {
		Err(_) if returned.get() => Ok(()),
		answer => answer.map(|_| ()),
	}
}

/// Whether nobody has come back to `key` since its wait ran out.
fn due(state: &State, key: &RoomKey) -> bool {
	state.rooms.vacancy_left(key, state.now()) == Some(0)
}
