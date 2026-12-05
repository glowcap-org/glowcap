//! What a room says about its messages and presence.
//!
//! A member's seat and facets decide what they may do. The room also
//! describes what it relays or retains and how readers may present it.
//! For example, an IRC bridge relays neither link previews nor typing.
//! A Rooms room invites readers to summarize its presence notices.
//! Line links, thread places and acts are also described here.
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
pub const MAX_FEATURE_BYTES: usize = crate::word::MAX_WORD_BYTES;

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
	/// The links a line carries, kept and repeated with it. A room that does
	/// not carry them takes the line without its links.
	Links,
	/// The place and the act a line carries, kept and repeated with it: the
	/// threads of the room. A room that does not carry them takes the line
	/// in the main stream, and its client offers no thread.
	Threads,
	/// Clients may summarize this room's joins, departures and disconnects.
	PresenceMoments,
}
impl Feature {
	pub const ALL: [Self; 7] = [
		Self::Previews,
		Self::Typing,
		Self::Retained,
		Self::Profiles,
		Self::Links,
		Self::Threads,
		Self::PresenceMoments,
	];
	pub const fn wire(self) -> &'static str {
		match self {
			Self::Previews => "previews",
			Self::Typing => "typing",
			Self::Retained => "retained",
			Self::Profiles => "profiles",
			Self::Links => "links",
			Self::Threads => "threads",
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
	/// What a poster's session needs to know and a page never draws.
	#[serde(skip)]
	pub links: bool,
	/// What a poster's session needs to know and a page never draws.
	#[serde(skip)]
	pub threads: bool,
}
fn is_false(value: &bool) -> bool {
	!*value
}

/// What one posted line carries beside its text and its files. A room takes
/// the parts it carries, and a poster sends it the line without the others.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Carried {
	pub previews: crate::open_graph::Selection,
	pub links: super::links::LineLinks,
	/// Where the line belongs: the main stream unless it opens or joins a thread.
	pub place: super::place::Place,
	/// What the line does to a live object, in a thread or a direct
	/// conversation.
	pub act: Option<super::act::Act>,
	/// The number its author keeps a direct line under. A room numbers its
	/// own lines, so a room line carries none.
	pub number: Option<super::message::LineId>,
}

impl Carried {
	/// What a reader takes of a line someone else wrote. Unreadable display
	/// parts are left out. A stated place must read, because dropping it
	/// would move a thread's line into the main stream.
	pub fn heard(
		text: &str,
		previews: Option<&str>,
		links: Option<&str>,
		place: Option<&str>,
		act: Option<&str>,
	) -> Result<Self, super::place::Invalid> {
		let place = super::place::Place::heard(place)?;
		let previews = previews.and_then(|encoded| crate::open_graph::Selection::decode(text, encoded).ok());
		let links = links.and_then(|encoded| super::links::LineLinks::decode(encoded).ok());
		Ok(Self {
			previews: previews.unwrap_or_default(),
			links: links.unwrap_or_default(),
			place,
			act: act.and_then(|encoded| super::act::Act::decode(encoded).ok()),
			number: None,
		})
	}
	/// What a poster's command says its line carries, from each part in the
	/// form the command gives it. Unlike `heard`, a part that does not read
	/// refuses the line, and so does a links value that names no links: a
	/// line without links sends no links value. Empty text stands for a links
	/// or act value the line does not carry, so a later part can follow it.
	pub fn said(
		text: &str,
		previews: Option<&str>,
		links: Option<&str>,
		act: Option<&str>,
	) -> Result<Self, super::post::Invalid> {
		use super::post::Invalid;
		let (links, act) = (
			links.filter(|value| !value.is_empty()),
			act.filter(|value| !value.is_empty()),
		);
		let previews = match previews {
			Some(encoded) => crate::open_graph::Selection::decode(text, encoded).map_err(Invalid::Previews)?,
			None => Default::default(),
		};
		let links = match links {
			Some(encoded) => match super::links::LineLinks::decode(encoded).map_err(Invalid::Links)? {
				links if links.is_empty() => return Err(Invalid::Links(super::links::Invalid::Empty)),
				links => links,
			},
			None => Default::default(),
		};
		let act = act
			.map(|encoded| super::act::Act::decode(encoded).map_err(Invalid::Act))
			.transpose()?;
		Ok(Self {
			previews,
			links,
			act,
			..Self::default()
		})
	}
	/// This line, placed where a poster's command says it belongs. A place
	/// that does not read refuses the line, and empty text stands for the
	/// main stream so a later part could follow it.
	pub fn placed(self, place: Option<&str>) -> Result<Self, super::post::Invalid> {
		let place = match place.filter(|value| !value.is_empty()) {
			Some(encoded) => super::place::Place::decode(encoded).map_err(super::post::Invalid::Place)?,
			None => super::place::Place::Main,
		};
		Ok(Self { place, ..self })
	}
	/// What a line carries once it is changed to `text`. A withdrawn line
	/// carries nothing but its place and number, which are where it belongs
	/// and what it is called for as long as it is a line. Any other keeps its links for as long as it is a line,
	/// and the previews its text still names. Neither keeps an act: an act is
	/// said once and is never edited.
	#[must_use]
	pub fn changed(&self, kind: super::message::ChangeKind, text: &str) -> Self {
		Self {
			place: self.place,
			number: self.number,
			..Self::changed_from(&self.previews, &self.links, kind, text)
		}
	}
	/// `changed` for a holder that keeps the two parts apart. The place is the
	/// holder's own to keep.
	#[must_use]
	pub fn changed_from(
		previews: &crate::open_graph::Selection,
		links: &super::links::LineLinks,
		kind: super::message::ChangeKind,
		text: &str,
	) -> Self {
		if kind == super::message::ChangeKind::Withdrawn {
			return Self::default();
		}
		Self {
			previews: previews.retained_for(text),
			links: links.clone(),
			..Self::default()
		}
	}
	/// The bytes these parts hold, for the budget of whoever keeps the line.
	#[must_use]
	pub fn retained_bytes(&self) -> usize {
		self.previews.retained_bytes()
			+ self.links.retained_bytes()
			+ self.act.as_ref().map_or(0, super::act::Act::retained_bytes)
	}
}

impl Carries {
	/// Everything this vocabulary names: what a Rooms room carries.
	pub const EVERYTHING: Self = Self {
		previews: true,
		typing: true,
		retained: true,
		profiles: true,
		links: true,
		threads: true,
		presence_moments: true,
	};
	/// Nothing: what a room bridged to IRC carries beyond its lines.
	pub const NOTHING: Self = Self {
		previews: false,
		typing: false,
		retained: false,
		profiles: false,
		links: false,
		threads: false,
		presence_moments: false,
	};
	pub const fn has(self, feature: Feature) -> bool {
		match feature {
			Feature::Previews => self.previews,
			Feature::Typing => self.typing,
			Feature::Retained => self.retained,
			Feature::Profiles => self.profiles,
			Feature::Links => self.links,
			Feature::Threads => self.threads,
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
				Some(Feature::Links) => carries.links = true,
				Some(Feature::Threads) => carries.threads = true,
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
	use crate::room::{act::Act, message::ChangeKind, place::Place};
	use alloc::vec;

	#[test]
	fn a_changed_line_keeps_its_links_until_it_is_withdrawn() {
		let said = "see https://example.com/a";
		let carried = Carried {
			previews: crate::open_graph::Selection::new(said, ["https://example.com/a"]).unwrap(),
			links: crate::room::links::LineLinks::fixture(),
			..Carried::default()
		};
		assert_eq!(carried.changed(ChangeKind::Edited, said), carried);
		let renamed = carried.changed(ChangeKind::Edited, "see nothing");
		assert!(renamed.previews.is_empty(), "a preview lasts while the text names it");
		assert_eq!(renamed.links, carried.links);
		assert_eq!(carried.changed(ChangeKind::Withdrawn, said), Carried::default());
		// A line keeps its place and number through every change, and loses its act.
		let word = crate::room::place::ThreadWord::from_bits(7);
		let number = crate::room::message::LineId::new(9);
		let acting = Carried {
			place: Place::In(word),
			number,
			act: Some(Act::new("ocapn://abc.tcp-testing-only/s/one", "stop", b"").unwrap()),
			..carried.clone()
		};
		for kind in [ChangeKind::Edited, ChangeKind::Refiled, ChangeKind::Withdrawn] {
			let changed = acting.changed(kind, said);
			assert_eq!(
				(changed.place, changed.number, changed.act),
				(Place::In(word), number, None),
				"{kind:?}"
			);
		}
		assert!(carried.retained_bytes() > renamed.retained_bytes());
	}

	#[test]
	fn a_poster_is_refused_a_part_that_does_not_read() {
		use crate::room::{links, post::Invalid};
		let said = "see https://example.com/a";
		let previews = r#"["https://example.com/a"]"#;
		let links_value = links::LineLinks::fixture().encode();
		assert_eq!(Carried::said(said, None, None, None), Ok(Carried::default()));
		assert_eq!(Carried::said(said, Some("[]"), None, None), Ok(Carried::default()));
		let both = Carried::said(said, Some(previews), Some(&links_value), None).unwrap();
		assert_eq!(both.previews.urls().len(), 1);
		assert_eq!(both.links, links::LineLinks::fixture());
		assert_eq!(
			Carried::said(said, Some("[]"), Some(&links_value), None).unwrap().links,
			both.links
		);
		assert_eq!(
			Carried::said("no url", Some(previews), None, None),
			Err(Invalid::Previews(crate::open_graph::SelectionError::Target))
		);
		assert_eq!(
			Carried::said(said, Some("[]"), Some("[]"), None),
			Err(Invalid::Links(links::Invalid::Empty))
		);
		assert_eq!(
			Carried::said(said, Some("[]"), Some("{"), None),
			Err(Invalid::Links(links::Invalid::Shape))
		);
		assert_eq!(
			Carried::heard(said, Some("[]"), Some("{"), None, None),
			Ok(Carried::default())
		);
		// A poster is refused an act that does not read, with nothing sent.
		assert_eq!(
			Carried::said(said, None, None, Some("[]")),
			Err(Invalid::Act(crate::room::act::Invalid::Shape))
		);
		assert_eq!(
			Carried::said(said, None, None, Some(r#"["https://example.com/","stop",""]"#)),
			Err(Invalid::Act(crate::room::act::Invalid::On))
		);
		// An act may follow an empty links value, which stands for none.
		let act = crate::room::act::Act::new("ocapn://abc.tcp-testing-only/s/one", "stop", b"").unwrap();
		let acting = Carried::said(said, Some("[]"), Some(""), Some(&act.encode())).unwrap();
		assert_eq!((acting.links.is_empty(), acting.act), (true, Some(act)));
		// Unreadable acts are display data; unreadable placement refuses the line.
		assert_eq!(
			Carried::heard(said, None, None, None, Some("[]")),
			Ok(Carried::default())
		);
		assert_eq!(
			Carried::heard(said, None, None, Some("in:x"), Some("[]")),
			Err(crate::room::place::Invalid::Word)
		);
	}

	#[test]
	fn a_statement_round_trips_through_its_words() {
		for carries in [Carries::EVERYTHING, Carries::NOTHING] {
			let words = carries.words();
			let read = Carries::read(words.iter().map(|word| Some(word.as_str()))).unwrap();
			assert_eq!(read, carries);
		}
		assert_eq!(
			Carries::EVERYTHING.words(),
			[
				"previews",
				"typing",
				"retained",
				"profiles",
				"links",
				"threads",
				"presence-moments"
			]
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
				links: false,
				threads: false,
				presence_moments: false,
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
