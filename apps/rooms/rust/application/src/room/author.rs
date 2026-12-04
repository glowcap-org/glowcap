//! A room-issued identity for a posting seat. It compares two lines in one
//! room generation and carries no capability.
use core::{fmt, num::NonZeroU8};
use serde::{Deserialize, Deserializer, Serialize, Serializer};

pub const LINE_TAG: &str = "line-author-v1";
pub const READ: &str = "roomSeatAuthor";
pub const CHARS: usize = 32;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Author {
	first: NonZeroU8,
	rest: [u8; 15],
}

impl Author {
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
