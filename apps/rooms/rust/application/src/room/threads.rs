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
	author::Author,
	links::LineLink,
	message::LineId,
	place::{Place, ThreadWord},
};
use alloc::{
	sync::{Arc, Weak},
	vec::Vec,
};

/// The most threads one room has open.
pub const MAX_OPEN: usize = 64;
/// Room membership method that reads standing links, one key-ordered page.
pub const PUBLICATIONS: &str = "threadPublications";
/// Participant membership method that sets its standing link.
pub const PUBLISH: &str = "publishThread";
/// The published lifetime answers this call when its hosted object ends.
pub const LIFETIME_ENDED: &str = "whenThreadPublicationEnds";
/// Notification that the room's standing links should be read again.
pub const PUBLICATIONS_CHANGED: &str = "threadPublicationsChanged";
/// A page fits sixteen maximum-length links within the reply's byte budget.
pub const PUBLICATION_PAGE: usize = 16;

/// Private authority to publish a standing link for one room thread. Its
/// public word identifies the thread, while only the publisher has the key.
#[derive(Clone)]
pub struct PublicationKey([u8; 32]);

impl PublicationKey {
	pub const BYTES: usize = 32;

	pub const fn from_bytes(bytes: [u8; Self::BYTES]) -> Self {
		Self(bytes)
	}

	/// Read the wire's fixed-width lowercase hex key.
	pub fn parse(text: &str) -> Option<Self> {
		let (first, rest) = (text.get(..32)?, text.get(32..)?);
		let mut bytes = [0; Self::BYTES];
		bytes[..16].copy_from_slice(&ThreadWord::new(first).ok()?.bits().to_be_bytes());
		bytes[16..].copy_from_slice(&ThreadWord::new(rest).ok()?.bits().to_be_bytes());
		Some(Self(bytes))
	}

	/// The wire key, sent only to the room that admits the publishing seat.
	pub fn encode(&self) -> alloc::string::String {
		crate::fields::lower_hex(&self.0)
	}

	/// The word which this key alone may publish for.
	pub fn word(&self) -> ThreadWord {
		use sha2::{Digest, Sha256};
		let mut hash = Sha256::new();
		hash.update(b"rooms-thread-publication-v1");
		hash.update(self.0);
		let mut bits = [0; 16];
		bits.copy_from_slice(&hash.finalize()[..16]);
		ThreadWord::from_bits(u128::from_be_bytes(bits))
	}
}

/// A line in a thread the room does not hold open: never opened, or retired.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct NotOpen;

/// Why a standing publication could not be changed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum PublishRefusal {
	NotOpen,
	OtherSeat,
}

/// The local monitor identifies the exact publication it was started for.
#[derive(Clone)]
pub struct PublicationIncarnation(Weak<dyn Send + Sync>);

/// The standing row owns its monitor. Dropping the row cancels the wait even
/// when the room or its seat ends without another call on the publication.
#[derive(Clone)]
struct Monitor(Arc<dyn Send + Sync>);

impl Monitor {
	fn start<M: Send + Sync + 'static>(start: impl FnOnce(PublicationIncarnation) -> M) -> Self {
		let guard = Arc::new_cyclic(|weak: &Weak<M>| start(PublicationIncarnation(weak.clone())));
		Self(guard)
	}
	fn matches(&self, incarnation: &PublicationIncarnation) -> bool {
		Weak::ptr_eq(&Arc::downgrade(&self.0), &incarnation.0)
	}
}
impl core::fmt::Debug for Monitor {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		f.write_str("Monitor")
	}
}
impl PartialEq for Monitor {
	fn eq(&self, other: &Self) -> bool {
		Arc::ptr_eq(&self.0, &other.0)
	}
}
impl Eq for Monitor {}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Publisher {
	author: Author,
	standing: Option<(LineLink, Monitor)>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Open {
	word: ThreadWord,
	/// The newest line the thread has had, withdrawn or not.
	last: LineId,
	/// Authority of a current seat, which a restored thread never inherits.
	publisher: Option<Publisher>,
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
			threads.0.push(Open {
				word,
				last,
				publisher: None,
			});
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
			Place::DirectSession => Err(NotOpen),
			Place::Main | Place::Opens(_) | Place::In(_) => Ok(()),
		}
	}

	/// Take in the line `id` said at `place`, which `admit` took or a holder
	/// of the same lines already counted. A line in a thread this set does not
	/// hold changes nothing, so a replay that meets rows of a retired thread
	/// leaves it retired.
	pub fn note(&mut self, place: Place, id: LineId) -> bool {
		let Some(word) = place.word() else { return false };

		match self.0.iter_mut().find(|open| open.word == word) {
			Some(open) => {
				open.last = open.last.max(id);
				false
			}
			None if matches!(place, Place::Opens(_)) => {
				self.0.push(Open {
					word,
					last: id,
					publisher: None,
				});
				if self.0.len() > MAX_OPEN
					&& let Some(oldest) = (0..self.0.len()).min_by_key(|at| self.0[*at].last)
				{
					return self
						.0
						.swap_remove(oldest)
						.publisher
						.is_some_and(|publisher| publisher.standing.is_some());
				}
				false
			}
			None => false,
		}
	}

	/// What a room can restore. Open words survive their message rows and a
	/// server restart. A fresh seat must prove its publishing authority again.
	pub(crate) fn durable(&self) -> Self {
		Self(
			self.0
				.iter()
				.map(|open| Open {
					word: open.word,
					last: open.last,
					publisher: None,
				})
				.collect(),
		)
	}

	pub(crate) fn publications(&self) -> impl Iterator<Item = (ThreadWord, Author, &LineLink)> {
		self.0.iter().filter_map(|open| {
			let publisher = open.publisher.as_ref()?;
			Some((open.word, publisher.author, &publisher.standing.as_ref()?.0))
		})
	}

	pub(crate) fn publish<M: Send + Sync + 'static>(
		&mut self,
		key: &PublicationKey,
		author: Author,
		link: LineLink,
		start: impl FnOnce(PublicationIncarnation) -> M,
	) -> Result<bool, PublishRefusal> {
		let word = key.word();
		let open = self
			.0
			.iter_mut()
			.find(|open| open.word == word)
			.ok_or(PublishRefusal::NotOpen)?;
		if let Some(publisher) = &open.publisher {
			if publisher.author != author {
				return Err(PublishRefusal::OtherSeat);
			}
			if publisher.standing.as_ref().is_some_and(|(held, _)| held == &link) {
				return Ok(false);
			}
		}
		open.publisher = Some(Publisher {
			author,
			standing: Some((link, Monitor::start(start))),
		});
		Ok(true)
	}

	pub(crate) fn end_publication(&mut self, word: ThreadWord, incarnation: &PublicationIncarnation) -> bool {
		let Some(publisher) = self
			.0
			.iter_mut()
			.find(|open| open.word == word)
			.and_then(|open| open.publisher.as_mut())
		else {
			return false;
		};
		if publisher
			.standing
			.as_ref()
			.is_some_and(|(_, monitor)| monitor.matches(incarnation))
		{
			publisher.standing = None;
			return true;
		}
		false
	}

	/// Ending a seat withdraws what it published, without closing any of the
	/// room's threads. The next publisher still needs the word's private key.
	pub(crate) fn release(&mut self, author: Author) -> bool {
		let mut changed = false;
		for open in &mut self.0 {
			if open
				.publisher
				.as_ref()
				.is_some_and(|publisher| publisher.author == author)
			{
				changed |= open
					.publisher
					.take()
					.is_some_and(|publisher| publisher.standing.is_some());
			}
		}
		changed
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
