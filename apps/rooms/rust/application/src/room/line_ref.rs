//! A reference to one line a member said: who said it, the id that names it
//! in its conversation, and when. A live object holds it to say which line
//! asked it or linked it, so a reader draws the line's speaker without
//! reading the conversation.
//!
//! The id is the room's own line id in a room. In a direct conversation it is
//! the number the line's author keeps it under, so the sender and the id
//! together name one line there, which two members' own numbers never do
//! alone.
use super::{
	author::Author,
	inbox::{MAX_NICK, valid_nick},
	message::LineId,
};
use alloc::string::String;
use serde::{Deserialize, Serialize};

/// The most bytes one reference takes as JSON: a sender at its widest, whose
/// UTF-16 units each take at most three bytes of UTF-8 and may each be
/// escaped, and the two numbers with the keys and quotes around them.
pub const MAX_JSON_BYTES: usize = 2 * 3 * MAX_NICK + 96 + super::author::CHARS + 12;

/// Why a reference cannot be made.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Invalid {
	/// The id is zero or past what a browser reads as a whole number.
	Id,
	/// The sender is not a name Rooms would answer to.
	From,
	/// The time is past what a browser reads as a whole number.
	At,
}
impl core::fmt::Display for Invalid {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		f.write_str(match self {
			Self::Id => "a line's id is a positive whole number a browser reads",
			Self::From => "a line's sender is a name Rooms answers to",
			Self::At => "a line's time is a whole number of milliseconds a browser reads",
		})
	}
}
impl core::error::Error for Invalid {}
impl From<Invalid> for String {
	fn from(invalid: Invalid) -> Self {
		alloc::format!("{invalid}")
	}
}

/// One line, named. Only [`LineRef::new`] makes one, and a reference read
/// from JSON meets the same rules.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(try_from = "Wire")]
pub struct LineRef {
	id: u64,
	from: String,
	at: u64,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	author: Option<Author>,
}

/// What a reference looks like on the wire, before it is held to the rules.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Wire {
	id: u64,
	from: String,
	at: u64,
	#[serde(default)]
	author: Option<Author>,
}

impl TryFrom<Wire> for LineRef {
	type Error = Invalid;
	fn try_from(wire: Wire) -> Result<Self, Invalid> {
		Self::new(wire.id, wire.from, wire.at).map(|line| line.with_author(wire.author))
	}
}

impl LineRef {
	/// The reference to line `id`, said by `from` at `at` milliseconds.
	pub fn new(id: u64, from: impl Into<String>, at: u64) -> Result<Self, Invalid> {
		let from = from.into();
		if LineId::new(id).is_none() {
			return Err(Invalid::Id);
		}
		if !valid_nick(&from) {
			return Err(Invalid::From);
		}
		if at > crate::fields::MAX_SAFE_INTEGER {
			return Err(Invalid::At);
		}
		Ok(Self {
			id,
			from,
			at,
			author: None,
		})
	}

	/// The room's own attribution, available on a live posted line.
	pub const fn with_author(mut self, author: Option<Author>) -> Self {
		self.author = author;
		self
	}
	pub const fn author(&self) -> Option<Author> {
		self.author
	}

	/// The line's id in its conversation: the room's line id in a room, and
	/// its author's own number in a direct conversation.
	pub const fn id(&self) -> u64 {
		self.id
	}
	/// The member who said the line.
	pub fn from(&self) -> &str {
		&self.from
	}
	/// When the line was said, in milliseconds.
	pub const fn at(&self) -> u64 {
		self.at
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn a_line_is_named_by_a_positive_id_a_nick_and_a_time() {
		let line = LineRef::new(7, "ann", 1_700_000_000_000).unwrap();
		assert_eq!((line.id(), line.from(), line.at()), (7, "ann", 1_700_000_000_000));
		assert_eq!(LineRef::new(0, "ann", 1), Err(Invalid::Id));
		assert_eq!(LineRef::new(1 << 53, "ann", 1), Err(Invalid::Id));
		assert_eq!(
			LineRef::new((1 << 53) - 1, "ann", 0).map(|line| line.id()),
			Ok((1 << 53) - 1)
		);
		assert_eq!(LineRef::new(1, "ann", 1 << 53), Err(Invalid::At));
	}

	#[test]
	fn a_sender_is_a_nick_rooms_answers_to() {
		for refused in ["", "room", "everyone", &"n".repeat(MAX_NICK + 1), "a\u{1b}b"] {
			assert_eq!(LineRef::new(1, refused, 1), Err(Invalid::From), "{refused:?}");
		}
		let widest = "\u{4e2d}".repeat(MAX_NICK);
		assert!(LineRef::new(1, widest, 1).is_ok());
	}

	#[test]
	fn a_reference_read_from_json_meets_the_same_rules() {
		let line = LineRef::new(3, "bo", 9).unwrap();
		let json = serde_json::to_string(&line).unwrap();
		assert_eq!(json, r#"{"id":3,"from":"bo","at":9}"#);
		assert_eq!(serde_json::from_str::<LineRef>(&json).unwrap(), line);
		for refused in [
			r#"{"id":0,"from":"bo","at":9}"#,
			r#"{"id":3,"from":"","at":9}"#,
			r#"{"id":3,"from":"bo","at":9007199254740992}"#,
			r#"{"id":3,"from":"bo","at":9,"extra":1}"#,
			r#"{"id":3,"from":"bo"}"#,
		] {
			assert!(serde_json::from_str::<LineRef>(refused).is_err(), "{refused}");
		}
	}

	#[test]
	fn the_widest_reference_fits_its_json_bound() {
		let from = "\u{4e2d}".repeat(MAX_NICK);
		let widest = LineRef::new((1 << 53) - 1, from, (1 << 53) - 1)
			.unwrap()
			.with_author(Author::parse("88888888888888888888888888888888"));
		let json = serde_json::to_string(&widest).unwrap();
		assert!(json.len() <= MAX_JSON_BYTES, "{} of {MAX_JSON_BYTES}", json.len());
	}
}
