//! A word: the short name one side of a contract chooses and the other side
//! matches or skips. A kind, a label, and a control's mark are words. A word
//! is taken exactly or refused, so two words that print alike are equal.
use alloc::string::String;
use serde::{Deserialize, Deserializer, Serialize, de::Error as _};

/// The longest word, in bytes. A word is matched and shown in a narrow place,
/// never read as prose, and this is the bound a room's carried features hold.
pub const MAX_WORD_BYTES: usize = 16;

/// Whether `text` is a word: a lowercase ASCII letter, then lowercase
/// letters, digits, and hyphens, within the bound.
pub fn shaped(text: &str) -> bool {
	shaped_within(text, MAX_WORD_BYTES)
}

/// Whether `text` has a word's shape within `max` bytes, for a name that is
/// longer than a word and spelled like one.
pub fn shaped_within(text: &str, max: usize) -> bool {
	let mut bytes = text.bytes();
	bytes.next().is_some_and(|first| first.is_ascii_lowercase())
		&& text.len() <= max
		&& bytes.all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-')
}

/// A word, valid by construction.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize)]
#[serde(transparent)]
pub struct Word(String);

impl Word {
	pub fn new(text: &str) -> Option<Self> {
		shaped(text).then(|| Self(text.into()))
	}
	pub fn as_str(&self) -> &str {
		&self.0
	}
}

impl core::fmt::Display for Word {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		f.write_str(&self.0)
	}
}

/// A word a peer sent is read back through the rule it was written under.
impl<'de> Deserialize<'de> for Word {
	fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
		let text = String::deserialize(d)?;
		if shaped(&text) {
			Ok(Self(text))
		} else {
			Err(D::Error::custom("not a word"))
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn a_word_is_taken_exactly_or_refused() {
		for text in ["a", "transcript", "tool-2", "abcdefghijklmnop"] {
			assert_eq!(Word::new(text).unwrap().as_str(), text);
		}
		for text in [
			"",
			"A",
			"1st",
			"-x",
			"two words",
			"caf\u{e9}",
			"abcdefghijklmnopq",
			"a_b",
		] {
			assert_eq!(Word::new(text), None, "{text:?}");
		}
	}

	#[test]
	fn a_peer_word_is_checked_when_read() {
		assert_eq!(
			serde_json::from_str::<Word>("\"steer\"").unwrap(),
			Word::new("steer").unwrap()
		);
		assert!(serde_json::from_str::<Word>("\"Steer\"").is_err());
		assert_eq!(
			serde_json::to_string(&Word::new("steer").unwrap()).unwrap(),
			"\"steer\""
		);
	}
}
