//! Where a line belongs: the main stream, or a thread of it.
//!
//! A thread is an agent's session in the room: an ordinary conversation
//! beside the main one. Whoever opens it mints its word, 128 bits written as
//! 32 lowercase hex characters, and says it on a main-stream line that
//! `Opens` it. That line is the thread's anchor in the main chat. Every
//! other line of the thread says it is `In` the word. A line with no place
//! part is `Main`.
//!
//! A word is taken exactly or refused. Whether the room has it open is the
//! room's fact, which `threads::Threads` holds. This module owns only the
//! value, its validating constructor, and its encoding.
use alloc::{format, string::String};

/// The tag before a line's place on the wire.
pub const WIRE_TAG: &str = "line-place-v1";
pub const WIRE_FIELDS: usize = 2;
/// The characters of a word.
pub const WORD_CHARS: usize = 32;
const OPENS: &str = "opens:";
const IN: &str = "in:";
const DIRECT_SESSION: &str = "direct-session";
/// The longest value `Place::encode` writes: a thread opener's.
pub const MAX_ENCODED_BYTES: usize = OPENS.len() + WORD_CHARS;

/// Why a place was refused.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Invalid {
	/// Neither a room thread place nor the direct session marker.
	Shape,
	/// A word that is not 32 lowercase hex characters.
	Word,
}
impl core::fmt::Display for Invalid {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		match self {
			Self::Shape => f.write_str("a line's place is opens: or in: and a thread word, or direct-session"),
			Self::Word => write!(f, "a thread word is {WORD_CHARS} lowercase hex characters"),
		}
	}
}
impl core::error::Error for Invalid {}
impl From<Invalid> for String {
	fn from(invalid: Invalid) -> Self {
		format!("{invalid}")
	}
}

/// A thread's word: 128 bits, valid by construction.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct ThreadWord(u128);

impl ThreadWord {
	/// The word `text` spells, when it is exactly 32 lowercase hex characters.
	pub fn new(text: &str) -> Result<Self, Invalid> {
		let hex = |byte: &u8| byte.is_ascii_digit() || (b'a'..=b'f').contains(byte);
		if text.len() != WORD_CHARS || !text.as_bytes().iter().all(hex) {
			return Err(Invalid::Word);
		}
		u128::from_str_radix(text, 16).map(Self).map_err(|_| Invalid::Word)
	}
	pub(super) const fn bits(self) -> u128 {
		self.0
	}
	/// A word from its 128 bits, for a minter.
	pub const fn from_bits(bits: u128) -> Self {
		Self(bits)
	}
}
impl core::fmt::Display for ThreadWord {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		write!(f, "{:032x}", self.0)
	}
}

/// Where one line belongs.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Place {
	/// The main stream.
	#[default]
	Main,
	/// The main-stream line that opens a thread, and anchors it there.
	Opens(ThreadWord),
	/// A line of an open thread.
	In(ThreadWord),
	/// A DM sent from the agent's session view. It shares the DM stream.
	DirectSession,
}

impl Place {
	/// The word of the thread this line opens or belongs to.
	pub const fn word(self) -> Option<ThreadWord> {
		match self {
			Self::Main | Self::DirectSession => None,
			Self::Opens(word) | Self::In(word) => Some(word),
		}
	}
	/// Whether the main chat shows this line: a thread's anchor is one.
	pub const fn in_main_stream(self) -> bool {
		!matches!(self, Self::In(_))
	}
	pub const fn in_direct(self) -> bool {
		matches!(self, Self::Main | Self::DirectSession)
	}
	/// The value after `WIRE_TAG`, or none for the main stream, which sends
	/// no place part.
	#[must_use]
	pub fn encode(self) -> Option<String> {
		match self {
			Self::Main => None,
			Self::Opens(word) => Some(format!("{OPENS}{word}")),
			Self::In(word) => Some(format!("{IN}{word}")),
			Self::DirectSession => Some(DIRECT_SESSION.into()),
		}
	}
	/// Read what `encode` wrote, and say which rule refused anything else.
	pub fn decode(value: &str) -> Result<Self, Invalid> {
		if value == DIRECT_SESSION {
			return Ok(Self::DirectSession);
		}
		if let Some(word) = value.strip_prefix(OPENS) {
			return ThreadWord::new(word).map(Self::Opens);
		}
		value
			.strip_prefix(IN)
			.ok_or(Invalid::Shape)
			.and_then(|word| ThreadWord::new(word).map(Self::In))
	}
	/// Missing placement is the main stream. A stated place must read, so a
	/// malformed thread line can never become a main-stream line.
	pub fn heard(value: Option<&str>) -> Result<Self, Invalid> {
		value
			.map(Self::decode)
			.transpose()
			.map(|place| place.unwrap_or_default())
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use alloc::string::ToString;

	const WORD: &str = "0123456789abcdef0123456789abcdef";

	#[test]
	fn a_word_is_taken_exactly_or_refused() {
		assert_eq!(ThreadWord::new(WORD).unwrap().to_string(), WORD);
		assert_eq!(ThreadWord::new(&"0".repeat(32)).unwrap(), ThreadWord::from_bits(0));
		for text in [
			"",
			&"0".repeat(31),
			&format!("{WORD}0"),
			&WORD.to_uppercase(),
			&format!("+{}", "0".repeat(31)),
			&WORD.replace('0', "g"),
			&WORD.replace('0', " "),
		] {
			assert_eq!(ThreadWord::new(text), Err(Invalid::Word), "{text:?}");
		}
	}

	#[test]
	fn a_place_reads_back_as_it_was_written() {
		let word = ThreadWord::new(WORD).unwrap();
		assert_eq!(Place::Main.encode(), None);
		for place in [Place::Opens(word), Place::In(word)] {
			let encoded = place.encode().unwrap();
			assert_eq!(Place::decode(&encoded), Ok(place), "{encoded}");
		}
		assert_eq!(Place::Opens(word).encode().unwrap(), format!("opens:{WORD}"));
		assert_eq!(Place::In(word).encode().unwrap(), format!("in:{WORD}"));
		for text in ["", "main", WORD, "opens", "in", "In:{WORD}"] {
			assert_eq!(Place::decode(text), Err(Invalid::Shape), "{text:?}");
		}
		assert_eq!(Place::decode("in:xyz"), Err(Invalid::Word));
		assert_eq!(Place::decode("opens:"), Err(Invalid::Word));
		assert_eq!(
			Place::decode(&format!("opens:{}", WORD.to_uppercase())),
			Err(Invalid::Word)
		);
	}

	#[test]
	fn a_reader_distinguishes_absent_placement_from_invalid_placement() {
		let word = ThreadWord::new(WORD).unwrap();
		assert_eq!(Place::heard(None), Ok(Place::Main));
		assert_eq!(Place::heard(Some("in:short")), Err(Invalid::Word));
		assert_eq!(Place::heard(Some("future:place")), Err(Invalid::Shape));
		assert_eq!(Place::heard(Some(&format!("in:{WORD}"))), Ok(Place::In(word)));
		assert!(Place::Opens(word).in_main_stream() && Place::Main.in_main_stream());
		assert!(!Place::In(word).in_main_stream());
		assert_eq!((Place::Main.word(), Place::In(word).word()), (None, Some(word)));
	}
}
