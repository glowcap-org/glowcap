//! What a room says about its messages and presence.
//!
//! A member's seat and facets decide what they may do. The room also
//! describes what it relays or retains and how readers may present it.
//! For example, an IRC bridge relays neither link previews nor typing.
//! A native room invites readers to summarize its presence notices.
//! The room says these things at arrival on the structured tail
//! `notify("room", "", "carries", ...features)` before the roster.
//!
//! The vocabulary is positive. A feature named is carried. One not named is
//! not. One a reader does not know is skipped. A room that never states the
//! fact has not said it lacks anything, and a reader keeps every control it
//! has, so an older room loses nothing and a newer one can be exact.
use alloc::{string::String, vec::Vec};
use serde::{Deserialize, Serialize};

/// The tag on the room line that states what the room carries.
pub use crate::protocol_data::CARRIES as TAG;
/// The most features one statement may name, and the longest name. Both are
/// bounds on a peer's line rather than on this vocabulary, which is shorter.
pub const MAX_FEATURES: usize = 16;
pub const MAX_FEATURE_BYTES: usize = 16;

/// One thing a room may carry, in the word the wire uses for it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Feature {
	/// The link previews a line keeps, the `postWithPreviews` verbs. A room
	/// that does not carry them takes the plain `post`, and a composer does
	/// not offer previews it would only drop.
	Previews,
	/// The ephemeral typing signal, relayed to the other members.
	Typing,
	/// Correlated receipts and reuse of acknowledged upload storage.
	Retained,
	/// Self-declared introductions scoped to current seats.
	Profiles,
	/// Clients may summarize this room's joins, departures and disconnects.
	PresenceMoments,
}
impl Feature {
	pub const ALL: [Self; 5] = [
		Self::Previews,
		Self::Typing,
		Self::Retained,
		Self::Profiles,
		Self::PresenceMoments,
	];
	pub const fn wire(self) -> &'static str {
		match self {
			Self::Previews => "previews",
			Self::Typing => "typing",
			Self::Retained => "retained",
			Self::Profiles => "profiles",
			Self::PresenceMoments => "presence-moments",
		}
	}
	pub fn parse(word: &str) -> Option<Self> {
		Self::ALL.into_iter().find(|feature| feature.wire() == word)
	}
}

/// What one room carries. JSON views expose the displayed features. Delivery
/// negotiation stays with the live membership that received the wire facts.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Carries {
	pub previews: bool,
	pub typing: bool,
	#[serde(default, skip_serializing_if = "is_false")]
	pub profiles: bool,
	/// The activity producer uses this to mark the notices it admits.
	#[serde(skip)]
	pub presence_moments: bool,
	/// Transport optimization, not a displayed room feature.
	#[serde(skip)]
	pub retained: bool,
}
fn is_false(value: &bool) -> bool {
	!*value
}

impl Carries {
	/// Everything this vocabulary names: what a Rooms room carries.
	pub const EVERYTHING: Self = Self {
		previews: true,
		typing: true,
		retained: true,
		profiles: true,
		presence_moments: true,
	};
	/// Nothing: what a room bridged to IRC carries beyond its lines.
	pub const NOTHING: Self = Self {
		previews: false,
		typing: false,
		retained: false,
		profiles: false,
		presence_moments: false,
	};
	pub const fn has(self, feature: Feature) -> bool {
		match feature {
			Feature::Previews => self.previews,
			Feature::Typing => self.typing,
			Feature::Retained => self.retained,
			Feature::Profiles => self.profiles,
			Feature::PresenceMoments => self.presence_moments,
		}
	}
	/// The features carried, in the wire's order.
	pub fn features(self) -> impl Iterator<Item = Feature> {
		Feature::ALL.into_iter().filter(move |feature| self.has(*feature))
	}
	/// The wire words, ready for a notice.
	pub fn words(self) -> Vec<String> {
		self.features().map(|feature| feature.wire().into()).collect()
	}
	/// Read a statement off its wire words. A word this vocabulary does not
	/// know is skipped, so a room may state a feature before every reader
	/// learns it. A statement past the bounds, or one carrying something that
	/// is not a word, is a room saying something malformed, and the right
	/// reading of that is that it said nothing.
	pub fn read<'a>(words: impl ExactSizeIterator<Item = Option<&'a str>>) -> Option<Self> {
		if words.len() > MAX_FEATURES {
			return None;
		}
		let mut carries = Self::default();
		for word in words {
			let word = word.filter(|word| !word.is_empty() && word.len() <= MAX_FEATURE_BYTES)?;
			match Feature::parse(word) {
				Some(Feature::Previews) => carries.previews = true,
				Some(Feature::Typing) => carries.typing = true,
				Some(Feature::Retained) => carries.retained = true,
				Some(Feature::Profiles) => carries.profiles = true,
				Some(Feature::PresenceMoments) => carries.presence_moments = true,
				None => {}
			}
		}
		Some(carries)
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use alloc::vec;

	#[test]
	fn a_statement_round_trips_through_its_words() {
		for carries in [Carries::EVERYTHING, Carries::NOTHING] {
			let words = carries.words();
			let read = Carries::read(words.iter().map(|word| Some(word.as_str()))).unwrap();
			assert_eq!(read, carries);
		}
		assert_eq!(
			Carries::EVERYTHING.words(),
			["previews", "typing", "retained", "profiles", "presence-moments"]
		);
		assert!(Carries::NOTHING.words().is_empty());
	}

	#[test]
	fn an_unknown_word_is_skipped_and_a_malformed_statement_is_nothing() {
		let read = Carries::read([Some("typing"), Some("holograms")].into_iter()).unwrap();
		assert_eq!(
			read,
			Carries {
				previews: false,
				typing: true,
				retained: false,
				profiles: false,
				presence_moments: false
			}
		);
		assert_eq!(Carries::read([Some("typing"), None].into_iter()), None, "not a word");
		assert_eq!(Carries::read([Some("")].into_iter()), None, "an empty word");
		let long = "x".repeat(17);
		assert_eq!(Carries::read([Some(long.as_str())].into_iter()), None, "past the bound");
		let many = vec![Some("typing"); MAX_FEATURES + 1];
		assert_eq!(Carries::read(many.into_iter()), None, "too many words");
	}
}
