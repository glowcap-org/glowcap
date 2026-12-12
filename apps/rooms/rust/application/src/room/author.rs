//! A room-issued identity for a member's seat. It compares two lines in one
//! room generation and carries no capability.
use core::{fmt, num::NonZeroU8};
use serde::{Deserialize, Deserializer, Serialize, Serializer};

pub const LINE_TAG: &str = "line-author-v1";
pub const READ: &str = "roomSeatAuthor";
pub const PRESENCE_CHANGED: &str = "roomAuthorPresenceChanged";
pub const CHARS: usize = 32;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Author {
	first: NonZeroU8,
	rest: [u8; 15],
}

/// A peer the server proved, as only that server names it: a digest of the
/// durable identity under the server's own secret. An author made from it
/// tells no member which peer holds a seat.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ProvedPeer(pub(crate) [u8; 16]);

impl Author {
	/// Derive once when seating a member. A proved peer keeps one author
	/// under one nickname, so the seat it takes after a reload or a reconnect
	/// still owns what its earlier seat asked. A connection that proved no
	/// peer has nothing to carry over, so each of its seats is a new author.
	/// A fresh room generation gives both a distinct namespace.
	pub(crate) fn seated(generation: &str, peer: Option<ProvedPeer>, nick: &str, seat: u64) -> Self {
		use sha2::{Digest, Sha256};
		let mut digest = Sha256::new();
		match peer {
			Some(peer) => {
				digest.update(b"rooms-peer-author-v1");
				digest.update(generation.as_bytes());
				digest.update(peer.0);
				digest.update(super::inbox::nick_key(nick).as_bytes());
			}
			None => {
				digest.update(b"rooms-seat-author-v1");
				digest.update(generation.as_bytes());
				digest.update(seat.to_be_bytes());
			}
		}
		let mut bytes = [0; 16];
		bytes.copy_from_slice(&digest.finalize()[..16]);
		let [first, rest @ ..] = bytes;
		Self {
			first: NonZeroU8::MIN | first,
			rest,
		}
	}

	pub fn parse(text: &str) -> Option<Self> {
		if text.len() != CHARS || !text.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)) {
			return None;
		}
		let [first, rest @ ..] = u128::from_str_radix(text, 16).ok()?.to_be_bytes();
		Some(Self {
			first: NonZeroU8::new(first)?,
			rest,
		})
	}
}

impl fmt::Display for Author {
	fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
		let mut bytes = [self.first.get(); 16];
		bytes[1..].copy_from_slice(&self.rest);
		write!(f, "{:032x}", u128::from_be_bytes(bytes))
	}
}
impl Serialize for Author {
	fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
		serializer.collect_str(self)
	}
}
impl<'de> Deserialize<'de> for Author {
	fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
		use serde::de::Error;
		let value = alloc::borrow::Cow::<str>::deserialize(deserializer)?;
		Self::parse(&value).ok_or_else(|| D::Error::custom("invalid room author"))
	}
}
