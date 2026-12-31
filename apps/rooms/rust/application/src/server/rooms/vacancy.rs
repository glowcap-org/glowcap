//! How long a private room waits for the people whose seats dropped. A seat is
//! a lease: a lost connection holds it for `SEAT_HELD_MS`, and leaving gives it
//! up at once. A private room can only be reached by someone who was let in, so
//! once nobody is in it and no seat is held it is deleted, with its links and
//! its messages. A listed room is never held here, because its name reopens it.
//!
//! The wait belongs to the room and names nobody. It grants no entry, so
//! whoever returns passes the same entrance as before.
use super::{Rooms, state::RoomKey};
use crate::{directory::creation::RecoveryKey, server::links::Authority};
use alloc::vec::Vec;

/// How long a seat outlives its connection, long enough to restart a page, a
/// session or this server.
pub const SEAT_HELD_MS: u64 = 5 * 60 * 1000;

/// What an empty private room is waiting for.
#[derive(Clone, Copy)]
pub(super) struct Vacancy {
	/// When the room is due to be deleted.
	until: u64,
	/// When the last dropped seat runs out. A room somebody has only opened
	/// waits for them and holds no seat, so leaving it still deletes it.
	seats: u64,
}

impl<C: Copy + Ord, R: Clone> Rooms<C, R> {
	/// Hold a seat of `room` that ended without its member giving it up.
	pub(super) fn hold_seat(&mut self, room: &RoomKey, now: u64) {
		if let Some(room) = self.rooms.get_mut(room) {
			room.seats_until = now + SEAT_HELD_MS;
		}
	}
	/// `room` is out of the index with its seats held until `seats`. A wait
	/// that already stands is kept, since nobody took a seat since.
	pub(super) fn vacate(&mut self, room: &RoomKey, seats: u64) {
		self.vacant
			.entry(room.clone())
			.or_insert(Vacancy { until: seats, seats });
	}
	/// Somebody opened `room` and has yet to enter it.
	pub(super) fn await_opener(&mut self, room: &RoomKey, now: u64) {
		let seats = self.vacant.get(room).map_or(0, |vacancy| vacancy.seats);
		let until = now + SEAT_HELD_MS;
		self.vacant.insert(room.clone(), Vacancy { until, seats });
	}
	/// Somebody took a seat, so `room` waits for nothing. Answers when the
	/// seats still held run out.
	pub(super) fn occupy(&mut self, room: &RoomKey) -> u64 {
		self.vacant.remove(room).map_or(0, |vacancy| vacancy.seats)
	}
	/// Start the whole wait over for a room that could not be deleted.
	pub fn wait_again(&mut self, room: &RoomKey, now: u64) {
		let until = now + SEAT_HELD_MS;
		if let Some(vacancy) = self.vacant.get_mut(room) {
			vacancy.until = until;
		}
	}
	/// Hold every private room `authority` or history names that nobody is in,
	/// and stop holding one that is listed now. A server that restarts holds
	/// them all, since it cannot tell a dropped seat from one given up.
	pub fn hold_private(&mut self, authority: &Authority, now: u64) {
		let listed = |key: &str| {
			authority
				.managed_room(key)
				.is_some_and(|managed| managed.policy.is_listed())
		};
		self.vacant.retain(|key, _| !listed(key.as_str()));
		let kept = self.history.iter().flat_map(|history| history.room_keys());
		let until = now + SEAT_HELD_MS;
		for name in authority.owned_names().chain(kept) {
			if !RecoveryKey::accepts(name) || listed(name) {
				continue;
			}
			let key = RoomKey::managed(name);
			if self.rooms.get(&key).is_none_or(|room| room.members.is_empty()) {
				self.vacant.entry(key).or_insert(Vacancy { until, seats: until });
			}
		}
	}
	/// When the next empty private room is due to be deleted.
	pub fn next_vacancy_deadline(&self) -> Option<u64> {
		self.vacant.values().map(|vacancy| vacancy.until).min()
	}
	/// The empty private rooms due to be deleted at `now`.
	pub fn vacated(&self, now: u64) -> Vec<RoomKey> {
		self.vacant
			.iter()
			.filter(|(_, vacancy)| vacancy.until <= now)
			.map(|(key, _)| key.clone())
			.collect()
	}
	/// `vacancy_left` for the durable `name` a room is filed under.
	pub fn expires_in(&self, name: &str, now: u64) -> Option<u64> {
		RecoveryKey::accepts(name)
			.then(|| self.vacancy_left(&RoomKey::managed(name), now))
			.flatten()
	}
	/// How long the empty private room `key` has left, or none for one that
	/// waits for nothing.
	pub fn vacancy_left(&self, key: &RoomKey, now: u64) -> Option<u64> {
		self.vacant.get(key).map(|vacancy| vacancy.until.saturating_sub(now))
	}
}
