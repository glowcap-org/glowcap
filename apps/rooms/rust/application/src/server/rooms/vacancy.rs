//! How long a room waits for the people whose seats dropped. A seat is a lease:
//! a lost connection holds it for `seat_held_ms`, and leaving gives it up at
//! once. Once nobody is in a room and no seat is held the room is deleted, with
//! its links and its messages.
//!
//! A held seat grants no entry, so whoever returns passes the same entrance as
//! before. It remembers whose it was only so that their return gives it back.
//!
//! An empty room waits only while it has something to delete: a row in the
//! server document, kept lines, or an opener yet to enter. Each of those is
//! bounded, so the rooms that wait are too.
use super::{
	MAX_ROOM_MEMBERS, MembershipKey, Rooms,
	state::{Member, Room, RoomKey},
};
use crate::{
	directory::creation::RecoveryKey,
	room::{inbox::same_nick, policy::RoomPolicy},
	server::links::Authority,
};
use alloc::{
	collections::{BTreeMap, BTreeSet, VecDeque},
	string::String,
	vec::Vec,
};

const PUBLIC_SEAT_HELD_MS: u64 = 5 * 60 * 1000;
const PRIVATE_SEAT_HELD_MS: u64 = 5 * 60 * 1000;

/// How long a seat in a room of this kind outlives its connection, long enough
/// to restart a page, a session or this server.
pub const fn seat_held_ms(policy: RoomPolicy) -> u64 {
	match policy {
		RoomPolicy::Open | RoomPolicy::Moderated => PUBLIC_SEAT_HELD_MS,
		RoomPolicy::Private => PRIVATE_SEAT_HELD_MS,
	}
}

/// One seat that ended without its member giving it up.
struct HeldSeat<C> {
	/// The connection it was taken over. One that is still open can take the
	/// seat back under another name, or under none.
	connection: C,
	nick: Option<String>,
	dropped: u64,
}

/// The seats a room holds, the one that dropped last at the back.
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
	fn hold<R>(&mut self, member: &Member<C, R>, now: u64, held_ms: u64) {
		self.seats.retain(|seat| seat.dropped + held_ms > now);
		// The seat dropped last runs out last, so the oldest makes room
		// without shortening the wait.
		if self.seats.len() == MAX_ROOM_MEMBERS {
			self.seats.pop_front();
		}
		self.seats.push_back(HeldSeat {
			connection: member.connection,
			nick: member.nick.clone(),
			dropped: now,
		});
	}
	/// When the last held seat runs out.
	fn until(&self, held_ms: u64) -> u64 {
		self.seats
			.back()
			.map_or(0, |seat| seat.dropped + held_ms)
			.max(self.unknown)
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

/// What an empty room is waiting for.
struct Vacancy<C> {
	/// When the room is due to be deleted. A room somebody has only opened
	/// waits for them and holds no seat, so leaving it still deletes it.
	until: u64,
	seats: HeldSeats<C>,
	/// The server document names the room, so it has something to delete even
	/// with no kept lines.
	owned: bool,
}

/// Every room that waits, with its deadline in order.
pub(super) struct Vacancies<C> {
	rooms: BTreeMap<RoomKey, Vacancy<C>>,
	/// Each waiting room once, under its current deadline.
	due: BTreeSet<(u64, RoomKey)>,
}

impl<C> Default for Vacancies<C> {
	fn default() -> Self {
		Self {
			rooms: BTreeMap::new(),
			due: BTreeSet::new(),
		}
	}
}

impl<C> Vacancies<C> {
	fn until(&self, room: &RoomKey) -> Option<u64> {
		self.rooms.get(room).map(|vacancy| vacancy.until)
	}
	fn insert(&mut self, room: RoomKey, vacancy: Vacancy<C>) {
		self.remove(&room);
		self.due.insert((vacancy.until, room.clone()));
		self.rooms.insert(room, vacancy);
	}
	fn wait_until(&mut self, room: &RoomKey, until: u64) {
		if let Some(vacancy) = self.rooms.get_mut(room) {
			self.due.remove(&(vacancy.until, room.clone()));
			vacancy.until = until;
			self.due.insert((until, room.clone()));
		}
	}
	fn remove(&mut self, room: &RoomKey) -> Option<Vacancy<C>> {
		let (room, vacancy) = self.rooms.remove_entry(room)?;
		self.due.remove(&(vacancy.until, room));
		Some(vacancy)
	}
}

/// The policy an empty room is held under. The document says a managed room's,
/// and the name of any other says which side it is on.
fn policy_of(name: &str, authority: &Authority) -> RoomPolicy {
	match authority.managed_room(name) {
		Some(managed) => managed.policy,
		None if RecoveryKey::accepts(name) => RoomPolicy::Private,
		None => RoomPolicy::Open,
	}
}

impl<C: Copy + Ord, R: Clone> Rooms<C, R> {
	/// Hold one seat of `room`, which is about to end without its member giving
	/// it up.
	pub(super) fn hold_seat(&mut self, room: &RoomKey, membership: MembershipKey, now: u64) {
		if let Some(Room {
			members, held, policy, ..
		}) = self.rooms.get_mut(room)
			&& let Some(member) = members.iter().find(|member| member.key == membership)
		{
			held.hold(member, now, seat_held_ms(*policy));
		}
	}
	/// Hold every seat of `room`, which is about to end under its members.
	pub(super) fn hold_seats(&mut self, room: &RoomKey, now: u64) {
		if let Some(Room {
			members, held, policy, ..
		}) = self.rooms.get_mut(room)
		{
			for member in members {
				held.hold(member, now, seat_held_ms(*policy));
			}
		}
	}
	/// `room` is out of the index, still holding its seats. A wait that already
	/// stands is kept, since nobody took a seat since.
	pub(super) fn vacate(&mut self, room: &mut Room<C, R>) {
		if !room.owned && !self.holds_history(&room.key) {
			self.vacant.remove(&room.key);
		} else if self.vacant.until(&room.key).is_none() {
			let seats = core::mem::take(&mut room.held);
			self.vacant.insert(
				room.key.clone(),
				Vacancy {
					until: seats.until(seat_held_ms(room.policy)),
					seats,
					owned: room.owned,
				},
			);
		}
	}
	/// Somebody opened `room` and has yet to enter it.
	pub(super) fn await_opener(&mut self, room: &RoomKey, now: u64) {
		let Some(Room { policy, owned, .. }) = self.rooms.get(room) else {
			return;
		};
		let (until, owned) = (now + seat_held_ms(*policy), *owned);
		if self.vacant.until(room).is_some() {
			self.vacant.wait_until(room, until);
		} else {
			self.vacant.insert(
				room.clone(),
				Vacancy {
					until,
					seats: HeldSeats::default(),
					owned,
				},
			);
		}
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
	pub fn wait_again(&mut self, room: &RoomKey, authority: &Authority, now: u64) {
		let held_ms = seat_held_ms(policy_of(room.durable_name(), authority));
		self.vacant.wait_until(room, now + held_ms);
	}
	/// The server let the kept lines of `room` go to make space. An empty room
	/// with nothing else to delete is gone with them.
	pub(super) fn history_evicted(&mut self, room: &RoomKey) {
		let waits_for_history = |vacancy: &Vacancy<C>| !vacancy.owned;
		if !self.rooms.contains_key(room) && self.vacant.rooms.get(room).is_some_and(waits_for_history) {
			self.vacant.remove(room);
		}
	}
	/// Match the rooms that wait to `authority`: every empty room it names or
	/// history keeps starts its wait, and one with nothing left to delete stops.
	/// A server that restarts holds them all, since it cannot tell a dropped
	/// seat from one given up.
	pub(super) fn hold_empty(&mut self, authority: &Authority, now: u64) {
		let owned: BTreeSet<RoomKey> = authority.owned_names().map(RoomKey::durable).collect();
		let kept: BTreeSet<RoomKey> = (self.history.iter())
			.flat_map(|history| history.room_keys())
			.map(RoomKey::from_text)
			.collect();
		let gone: Vec<RoomKey> = (self.vacant.rooms.keys())
			.filter(|key| !owned.contains(key) && !kept.contains(key) && !self.rooms.contains_key(key))
			.cloned()
			.collect();
		for key in &gone {
			self.vacant.remove(key);
		}
		for key in owned.union(&kept) {
			let is_owned = owned.contains(key);
			if let Some(vacancy) = self.vacant.rooms.get_mut(key) {
				vacancy.owned = is_owned;
			} else if self.rooms.get(key).is_none_or(|room| room.members.is_empty()) {
				let until = now + seat_held_ms(policy_of(key.durable_name(), authority));
				self.vacant.insert(
					key.clone(),
					Vacancy {
						until,
						seats: HeldSeats {
							seats: VecDeque::new(),
							unknown: until,
						},
						owned: is_owned,
					},
				);
			}
		}
	}
	/// When the next empty room is due to be deleted.
	pub fn next_vacancy_deadline(&self) -> Option<u64> {
		self.vacant.due.first().map(|(until, _)| *until)
	}
	/// The empty rooms due to be deleted at `now`.
	pub fn vacated(&self, now: u64) -> Vec<RoomKey> {
		(self.vacant.due.iter())
			.take_while(|(until, _)| *until <= now)
			.map(|(_, room)| room.clone())
			.collect()
	}
	/// `vacancy_left` for the durable `name` a room is filed under.
	pub fn expires_in(&self, name: &str, now: u64) -> Option<u64> {
		self.vacancy_left(&RoomKey::durable(name), now)
	}
	/// How long the empty room `key` has left, or none for one that waits for
	/// nothing.
	pub fn vacancy_left(&self, key: &RoomKey, now: u64) -> Option<u64> {
		self.vacant.until(key).map(|until| until.saturating_sub(now))
	}
	/// Stop waiting for `room`, which is deleted.
	pub(super) fn stop_waiting(&mut self, room: &RoomKey) {
		self.vacant.remove(room);
	}
}
