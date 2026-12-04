//! The threads a room has open.
//!
//! A thread is open from the line that `Opens` its word until the room
//! retires it. An opener of a word already open keeps it open, and an opener
//! of a retired word opens it again. The set belongs to the room, not to the
//! window of lines the room keeps, so a thread outlives its opener scrolling
//! out of history, and withdrawing the opener does not close it. A room holds at most `MAX_OPEN`
//! at once. Opening one more retires the thread whose newest line is oldest:
//! its lines stay in history, and a new line to it is refused like a line to
//! a word that was never opened.
//!
//! One type serves each holder of the set: the live room admits and notes
//! lines, the history it persists notes the same lines, and a file's replay
//! notes the rows it holds. Noting is deterministic, so every holder that
//! sees the same lines holds the same set.
use super::{
	message::LineId,
	place::{Place, ThreadWord},
};
use alloc::vec::Vec;

/// The most threads one room has open.
pub const MAX_OPEN: usize = 64;

/// A line in a thread the room does not hold open: never opened, or retired.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct NotOpen;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Open {
	word: ThreadWord,
	/// The newest line the thread has had, withdrawn or not.
	last: LineId,
}

/// The open threads of one room, in no particular order.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Threads(Vec<Open>);

impl Threads {
	/// The set a persisted header names, or none when it repeats a word or
	/// holds more than a room can.
	pub fn restore(open: impl IntoIterator<Item = (ThreadWord, LineId)>) -> Option<Self> {
		let mut threads = Self::default();
		for (word, last) in open {
			if threads.is_open(word) || threads.0.len() == MAX_OPEN {
				return None;
			}
			threads.0.push(Open { word, last });
		}
		Some(threads)
	}
	pub fn is_empty(&self) -> bool {
		self.0.is_empty()
	}
	pub fn len(&self) -> usize {
		self.0.len()
	}
	pub fn is_open(&self, word: ThreadWord) -> bool {
		self.0.iter().any(|open| open.word == word)
	}
	/// Each open thread and the id of its newest line.
	pub fn iter(&self) -> impl ExactSizeIterator<Item = (ThreadWord, LineId)> + '_ {
		self.0.iter().map(|open| (open.word, open.last))
	}

	/// Whether the room takes a line at `place`. It takes the main stream and
	/// every opener, and a line in a thread only while that thread is open.
	pub fn admit(&self, place: Place) -> Result<(), NotOpen> {
		match place {
			Place::In(word) if !self.is_open(word) => Err(NotOpen),
			Place::Main | Place::Opens(_) | Place::In(_) => Ok(()),
		}
	}

	/// Take in the line `id` said at `place`, which `admit` took or a holder
	/// of the same lines already counted. A line in a thread this set does not
	/// hold changes nothing, so a replay that meets rows of a retired thread
	/// leaves it retired.
	pub fn note(&mut self, place: Place, id: LineId) {
		let Some(word) = place.word() else { return };
		match self.0.iter_mut().find(|open| open.word == word) {
			Some(open) => open.last = open.last.max(id),
			None if matches!(place, Place::Opens(_)) => {
				self.0.push(Open { word, last: id });
				if self.0.len() > MAX_OPEN
					&& let Some(oldest) = (0..self.0.len()).min_by_key(|at| self.0[*at].last)
				{
					self.0.swap_remove(oldest);
				}
			}
			None => {}
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use alloc::vec;

	fn word(bits: u128) -> ThreadWord {
		ThreadWord::from_bits(bits)
	}
	fn id(value: u64) -> LineId {
		LineId::new(value).unwrap()
	}

	#[test]
	fn a_thread_opens_and_takes_lines_while_it_is_open() {
		let mut threads = Threads::default();
		let (one, two) = (word(1), word(2));
		assert_eq!(threads.admit(Place::Main), Ok(()));
		assert_eq!(threads.admit(Place::In(one)), Err(NotOpen));
		assert_eq!(threads.admit(Place::Opens(one)), Ok(()));
		threads.note(Place::Opens(one), id(1));
		assert_eq!(threads.admit(Place::In(one)), Ok(()));
		assert_eq!(threads.admit(Place::In(two)), Err(NotOpen));
		threads.note(Place::In(one), id(4));
		threads.note(Place::In(two), id(5));
		assert_eq!(threads.iter().collect::<Vec<_>>(), [(one, id(4))]);
		// An opener of an open word keeps it open as its newest line.
		assert_eq!(threads.admit(Place::Opens(one)), Ok(()));
		threads.note(Place::Opens(one), id(6));
		assert_eq!(threads.iter().collect::<Vec<_>>(), [(one, id(6))]);
	}

	#[test]
	fn the_bound_retires_the_thread_whose_newest_line_is_oldest() {
		let mut threads = Threads::default();
		for at in 1..=MAX_OPEN as u64 {
			threads.note(Place::Opens(word(at.into())), id(at));
		}
		// The first thread speaks again, so the second is now the stalest.
		threads.note(Place::In(word(1)), id(MAX_OPEN as u64 + 1));
		threads.note(Place::Opens(word(1000)), id(MAX_OPEN as u64 + 2));
		assert_eq!(threads.len(), MAX_OPEN);
		assert!(threads.is_open(word(1)) && threads.is_open(word(1000)));
		assert!(!threads.is_open(word(2)));
		assert_eq!(threads.admit(Place::In(word(2))), Err(NotOpen));
		threads.note(Place::Opens(word(2)), id(MAX_OPEN as u64 + 3));
		assert!(threads.is_open(word(2)), "an opener opens a retired word again");
	}

	#[test]
	fn a_restored_set_refuses_what_no_room_could_hold() {
		let held = vec![(word(1), id(3)), (word(2), id(4))];
		assert_eq!(Threads::restore(held.clone()).unwrap().iter().collect::<Vec<_>>(), held);
		assert_eq!(Threads::restore([(word(1), id(3)), (word(1), id(4))]), None);
		let many = (0..=MAX_OPEN as u64).map(|at| (word(at.into()), id(at + 1)));
		assert_eq!(Threads::restore(many), None);
	}
}
