//! The kinds a session knows. Each is a word, how a host opens an object of
//! the kind, and how a follower begins a copy of one.
use super::{
	Live,
	followed::{self, Followed},
	hosted::{self, Opened},
	terminal::Terminal,
	transcript::Transcript,
};
use alloc::boxed::Box;

/// A kind a session can host and follow.
#[derive(Clone, Copy)]
pub struct Kind {
	word: &'static str,
	sent_bytes: usize,
	open: fn(&[u8]) -> Opened,
	read: fn() -> Box<dyn Followed>,
}

impl Kind {
	pub const fn of<S: Live + 'static>() -> Self {
		Self {
			word: S::KIND,
			sent_bytes: S::MAX_SENT_BYTES,
			open: hosted::open::<S>,
			read: followed::read::<S>,
		}
	}
	/// The word a link names this kind by.
	pub fn word(&self) -> &'static str {
		self.word
	}
	/// The most bytes one send of this kind takes. A state a copy writes
	/// is never longer.
	pub const fn max_sent_bytes(&self) -> usize {
		self.sent_bytes
	}
	/// Open an object from a state in the kind's encoding.
	pub fn open(&self, state: &[u8]) -> Opened {
		(self.open)(state)
	}
	/// Begin a copy of an object of this kind, before its first send.
	pub fn read(&self) -> Box<dyn Followed> {
		(self.read)()
	}
}

/// The kinds every Rooms session knows. A session with kinds of its own adds
/// them to these.
pub const KINDS: [Kind; 2] = [Kind::of::<Transcript>(), Kind::of::<Terminal>()];
