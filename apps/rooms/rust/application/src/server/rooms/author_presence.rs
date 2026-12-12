//! Exact-author presence in a room generation. Recent absences retain just
//! enough identity to confirm a deadline without retaining a member or a seat.
use super::{MembershipKey, Refusal, RoomKey, Rooms};
use crate::{fields::MAX_SAFE_INTEGER, room::author::Author};
use alloc::collections::{BTreeMap, VecDeque};

pub const READ: &str = "roomAuthorPresence";
const RECENT_DEPARTURES: usize = 64;

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub enum Presence {
	#[default]
	Unknown,
	Online,
	Offline(u64),
}

#[derive(Default)]
pub(super) struct Authors {
	seats: BTreeMap<Author, usize>,
	absent: BTreeMap<Author, u64>,
	departures: VecDeque<(Author, u64)>,
	revision: u64,
}

impl Authors {
	pub(super) fn seat(&mut self, author: Author) {
		let seats = self.seats.entry(author).or_default();
		*seats += 1;
		self.absent.remove(&author);
	}

	pub(super) fn leave(&mut self, author: Author) {
		let alloc::collections::btree_map::Entry::Occupied(mut seats) = self.seats.entry(author) else {
			return;
		};
		*seats.get_mut() -= 1;
		if *seats.get() != 0 {
			return;
		}
		seats.remove();
		if self.revision == MAX_SAFE_INTEGER {
			return;
		}
		self.revision += 1;
		self.absent.insert(author, self.revision);
		if self.departures.len() == RECENT_DEPARTURES
			&& let Some((evicted, stamp)) = self.departures.pop_front()
			&& self.absent.get(&evicted) == Some(&stamp)
		{
			self.absent.remove(&evicted);
		}
		self.departures.push_back((author, self.revision));
	}

	fn get(&self, author: Author) -> Presence {
		if self.seats.contains_key(&author) {
			Presence::Online
		} else {
			self.absent
				.get(&author)
				.copied()
				.map_or(Presence::Unknown, Presence::Offline)
		}
	}
}

impl<C: Copy + Ord, R: Clone> Rooms<C, R> {
	pub fn author_presence(&self, room: &RoomKey, seat: MembershipKey, author: Author) -> Result<Presence, Refusal> {
		self.membership_kind(room, seat)?;
		Ok(self.rooms[room].authors.get(author))
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	fn author(number: usize) -> Author {
		Author::parse(&alloc::format!("01{number:030x}")).unwrap()
	}

	#[test]
	fn a_replacement_keeps_one_author_online_and_a_later_departure_has_a_fresh_id() {
		let first = author(1);
		let other = author(2);
		let mut held = Authors::default();
		held.seat(first);
		held.seat(first);
		held.leave(first);
		assert_eq!(held.get(first), Presence::Online);
		held.leave(first);
		assert_eq!(held.get(first), Presence::Offline(1));
		held.seat(other);
		assert_eq!(held.get(first), Presence::Offline(1));
		held.seat(first);
		held.leave(first);
		assert_eq!(held.get(first), Presence::Offline(2));
	}

	#[test]
	fn a_departure_falls_out_of_bounded_history_without_reusing_its_id() {
		let first = author(1);
		let mut held = Authors::default();
		held.seat(first);
		held.leave(first);
		for number in 2..RECENT_DEPARTURES + 2 {
			let subject = author(number);
			held.seat(subject);
			held.leave(subject);
		}
		assert_eq!(held.get(first), Presence::Unknown);
		held.seat(first);
		held.leave(first);
		assert_eq!(held.get(first), Presence::Offline(RECENT_DEPARTURES as u64 + 2));
	}
}
