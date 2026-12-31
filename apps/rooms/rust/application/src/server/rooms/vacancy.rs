//! How long a private room waits for the people whose seats dropped. A seat is
//! a lease: a lost connection holds it for `SEAT_HELD_MS`, and leaving gives it
//! up at once. A private room can only be reached by someone who was let in, so
//! once nobody is in it and no seat is held it is deleted, with its links and
//! its messages. A listed room is never held here, because its name reopens it.
//!
//! A held seat grants no entry, so whoever returns passes the same entrance as
//! before. It remembers whose it was only so that their return gives it back.
use super::{
	MAX_ROOM_MEMBERS, MembershipKey, Rooms,
	state::{Member, Room, RoomKey},
};
use crate::{directory::creation::RecoveryKey, room::inbox::same_nick, server::links::Authority};
use alloc::{collections::VecDeque, string::String, vec::Vec};

/// How long a seat outlives its connection, long enough to restart a page, a
/// session or this server.
pub const SEAT_HELD_MS: u64 = 5 * 60 * 1000;

/// One seat that ended without its member giving it up.
struct HeldSeat<C> {
	/// The connection it was taken over. One that is still open can take the
	/// seat back under another name, or under none.
	connection: C,
	nick: Option<String>,
	until: u64,
}

/// The seats a room holds, the one that runs out last at the back.
pub(super) struct HeldSeats<C> {
	seats: VecDeque<HeldSeat<C>>,
	/// When the seats of a server that restarted run out. Nothing says whose
	/// they were, so nobody's return gives them back.
	unknown: u64,
}

impl<C> Default for HeldSeats<C> {
	fn default() -> Self {
		Self {
			seats: VecDeque::new(),
			unknown: 0,
		}
	}
}

impl<C: Copy + PartialEq> HeldSeats<C> {
	fn hold<R>(&mut self, member: &Member<C, R>, now: u64) {
		self.seats.retain(|seat| seat.until > now);
		// The seat dropped last runs out last, so the oldest makes room
		// without shortening the wait.
		if self.seats.len() == MAX_ROOM_MEMBERS {
			self.seats.pop_front();
		}
		self.seats.push_back(HeldSeat {
			connection: member.connection,
			nick: member.nick.clone(),
			until: now + SEAT_HELD_MS,
		});
	}
	/// When the last held seat runs out.
	fn until(&self) -> u64 {
		self.seats.back().map_or(0, |seat| seat.until).max(self.unknown)
	}
	/// `connection` sits down as `nick`, so the seats it left and the ones held
	/// under that name are taken. Answers the other name it left under.
	pub fn take_back(&mut self, connection: C, nick: Option<&str>) -> Option<String> {
		let mut other = None;
		self.seats.retain_mut(|seat| {
			let named = matches!((&seat.nick, nick), (Some(held), Some(nick)) if same_nick(held, nick));
			if !named && seat.connection == connection {
				other = seat.nick.take().or(other.take());
			}
			!named && seat.connection != connection
		});
		other
	}
}

/// What an empty private room is waiting for.
pub(super) struct Vacancy<C> {
	/// When the room is due to be deleted. A room somebody has only opened
	/// waits for them and holds no seat, so leaving it still deletes it.
	until: u64,
	seats: HeldSeats<C>,
}

impl<C: Copy + Ord, R: Clone> Rooms<C, R> {
	/// Hold one seat of `room`, which is about to end without its member giving
	/// it up.
	pub(super) fn hold_seat(&mut self, room: &RoomKey, membership: MembershipKey, now: u64) {
		if let Some(Room { members, held, .. }) = self.rooms.get_mut(room)
			&& let Some(member) = members.iter().find(|member| member.key == membership)
		{
			held.hold(member, now);
		}
	}
	/// Hold every seat of `room`, which is about to end under its members.
	pub(super) fn hold_seats(&mut self, room: &RoomKey, now: u64) {
		if let Some(Room { members, held, .. }) = self.rooms.get_mut(room) {
			for member in members {
				held.hold(member, now);
			}
		}
	}
	/// `room` is out of the index, still holding `seats`. A wait that already
	/// stands is kept, since nobody took a seat since.
	pub(super) fn vacate(&mut self, room: &RoomKey, seats: HeldSeats<C>) {
		self.vacant.entry(room.clone()).or_insert_with(|| Vacancy {
			until: seats.until(),
			seats,
		});
	}
	/// Somebody opened `room` and has yet to enter it.
	pub(super) fn await_opener(&mut self, room: &RoomKey, now: u64) {
		let vacancy = self.vacant.entry(room.clone()).or_insert_with(|| Vacancy {
			until: 0,
			seats: HeldSeats::default(),
		});
		vacancy.until = now + SEAT_HELD_MS;
	}
	/// Somebody took a seat, so `room` waits for nothing, and the live room
	/// holds what is left of its seats.
	pub(super) fn occupy(&mut self, room: &RoomKey) {
		if let Some(vacancy) = self.vacant.remove(room)
			&& let Some(room) = self.rooms.get_mut(room)
		{
			room.held = vacancy.seats;
		}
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
				self.vacant.entry(key).or_insert_with(|| Vacancy {
					until,
					seats: HeldSeats {
						seats: VecDeque::new(),
						unknown: until,
					},
				});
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
