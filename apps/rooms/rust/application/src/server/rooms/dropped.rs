//! The seats of one room that ended without their members leaving. The same
//! record says who the room shows as offline and how long an empty room waits
//! for them, so the two cannot disagree.
//!
//! A dropped seat grants no entry, so whoever returns passes the same entrance
//! as before. It remembers whose it was only so that their return clears it.
use super::{MAX_ROOM_OFFLINE, state::Member};
use crate::room::inbox::nick_key;
use alloc::{collections::VecDeque, string::String, vec::Vec};

struct Seat<C> {
	/// The connection it was taken over. One that is still open can take the
	/// seat back under another name, or under none.
	connection: C,
	/// None for a watcher, who the room only counts.
	name: Option<Name>,
	/// Whether the room shows the name as offline. It shows no watcher, and no
	/// member it put out, since everybody heard them leave.
	shown: bool,
	dropped: u64,
}

struct Name {
	nick: String,
	/// Computed once, so an arrival compares keys without folding every row.
	key: String,
}

/// Bounded, with the seat that dropped last at the back. A name stays shown
/// after its seat has run out, and any other seat goes then.
pub(super) struct DroppedSeats<C> {
	seats: VecDeque<Seat<C>>,
	/// When the seats of a server that restarted run out. Nothing says whose
	/// they were, so nobody's return gives them back.
	unknown: u64,
}

impl<C> Default for DroppedSeats<C> {
	fn default() -> Self {
		Self::unknown(0)
	}
}

impl<C> DroppedSeats<C> {
	pub fn unknown(until: u64) -> Self {
		Self {
			seats: VecDeque::new(),
			unknown: until,
		}
	}
	/// When the last seat runs out.
	pub fn until(&self, held_ms: u64) -> u64 {
		self.seats
			.back()
			.map_or(0, |seat| seat.dropped + held_ms)
			.max(self.unknown)
	}
	/// Everyone the room shows as offline, oldest first.
	pub fn offline(&self) -> impl Iterator<Item = &str> + '_ {
		(self.seats.iter())
			.filter(|seat| seat.shown)
			.filter_map(|seat| Some(seat.name.as_ref()?.nick.as_str()))
	}
}

impl<C: Copy + PartialEq> DroppedSeats<C> {
	/// Answers the offline name that made room for this one.
	pub fn hold<R>(&mut self, member: &Member<C, R>, shown: bool, now: u64, held_ms: u64) -> Option<String> {
		self.seats.retain(|seat| seat.shown || seat.dropped + held_ms > now);
		// This seat runs out last, so whichever makes room for it shortens no
		// wait. One the room shows nobody goes before an offline name does.
		let evicted = if self.seats.len() == MAX_ROOM_OFFLINE {
			let unseen = self.seats.iter().position(|seat| !seat.shown);
			self.seats.remove(unseen.unwrap_or(0))
		} else {
			None
		};
		self.seats.push_back(Seat {
			connection: member.connection,
			name: member.nick.as_ref().map(|nick| Name {
				nick: nick.clone(),
				key: nick_key(nick),
			}),
			shown: shown && member.nick.is_some(),
			dropped: now,
		});
		evicted
			.filter(|seat| seat.shown)
			.and_then(|seat| seat.name)
			.map(|name| name.nick)
	}
	/// `connection` sits down as `nick`, so the seats it left and the ones
	/// under that name are taken. Nothing tells one watcher from another, so
	/// one who `arrives` takes the watching seat that dropped first.
	/// Answers the offline names that are now shown otherwise or not at all.
	pub fn take_back(&mut self, connection: C, nick: Option<&str>, arrives: bool) -> Vec<String> {
		let mut stale = Vec::new();
		if self.seats.is_empty() {
			return stale;
		}
		if arrives
			&& nick.is_none()
			&& !self.seats.iter().any(|seat| seat.connection == connection)
			&& let Some(watched) = self.seats.iter().position(|seat| seat.name.is_none())
		{
			self.seats.remove(watched);
		}
		let key = nick.map(nick_key);
		self.seats.retain_mut(|seat| {
			let named = key.is_some() && seat.name.as_ref().map(|name| &name.key) == key.as_ref();
			if !named && seat.connection != connection {
				return true;
			}
			if seat.shown
				&& let Some(name) = seat.name.take()
				&& Some(name.nick.as_str()) != nick
			{
				stale.push(name.nick);
			}
			false
		});
		stale
	}
}
