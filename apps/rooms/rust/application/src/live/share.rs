//! What a share shows and how a follower follows it.
//!
//! A share is a link with two settings its host chose: a detail level and the
//! control words it includes. A follower adds one of its own, the depth. The
//! three together decide what a copy holds, and the source applies them, so a
//! reader cannot widen what it was given.
use crate::word::Word;
use alloc::vec::Vec;
use serde::{Deserialize, Serialize};

/// The most control words one share includes.
pub const MAX_CONTROL_WORDS: usize = 4;

/// How much of a state a share shows. Each kind says what its outline holds.
/// The word is the name an operator gives the detail and a stored setting keeps.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Detail {
	#[default]
	Outline,
	Full,
}

impl Detail {
	/// The word a share's maker says for this detail.
	pub const fn word(self) -> &'static str {
		match self {
			Self::Outline => "outline",
			Self::Full => "full",
		}
	}
	pub fn named(word: &str) -> Option<Self> {
		[Self::Outline, Self::Full]
			.into_iter()
			.find(|detail| detail.word() == word)
	}
}

/// How much of what its share shows a follower asks for. Brief is the head
/// and the most recent content, small enough to send to every reader of a
/// line. Whole is everything the share shows.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Depth {
	Brief,
	Whole,
}

impl Depth {
	pub const ALL: [Self; 2] = [Self::Brief, Self::Whole];
	/// The word a follower says for this depth.
	pub const fn word(self) -> &'static str {
		match self {
			Self::Brief => "brief",
			Self::Whole => "whole",
		}
	}
	pub fn named(word: &str) -> Option<Self> {
		Self::ALL.into_iter().find(|depth| depth.word() == word)
	}
}

/// The control words a share includes: a small set, kept in order so two
/// shares that include the same words are equal.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Controls(Vec<Word>);

impl Controls {
	pub const fn none() -> Self {
		Self(Vec::new())
	}
	/// Take the words exactly, or refuse them: a word named twice or more
	/// words than a share includes is a mistake to report, not to repair.
	pub fn new(words: impl IntoIterator<Item = Word>) -> Option<Self> {
		let mut kept: Vec<Word> = words.into_iter().collect();
		kept.sort();
		let distinct = kept.windows(2).all(|pair| pair[0] != pair[1]);
		(distinct && kept.len() <= MAX_CONTROL_WORDS).then_some(Self(kept))
	}
	pub fn includes(&self, word: &Word) -> bool {
		self.0.binary_search(word).is_ok()
	}
	pub fn words(&self) -> &[Word] {
		&self.0
	}
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Share {
	pub detail: Detail,
	pub controls: Controls,
}

impl Share {
	/// The control as this share shows it: the same control when the share
	/// includes its word, and nothing otherwise.
	pub fn control(&self, control: &Option<Control>) -> Option<Control> {
		control
			.as_ref()
			.filter(|control| self.controls.includes(&control.word))
			.cloned()
	}
}

/// One follower's share and the depth it asked for.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Follow {
	pub share: Share,
	pub depth: Depth,
}

impl Follow {
	/// Whether the follower holds everything its object holds: full detail
	/// at whole depth. Each kind says what a lesser follow leaves out.
	pub fn whole(&self) -> bool {
		self.share.detail == Detail::Full && self.depth == Depth::Whole
	}
}

/// The number a value gives one reference held beside it. Whoever holds the
/// value holds the reference, and the number alone reaches nothing.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Held(pub u32);

/// A reference that acts on a live object, marked with the word a share must
/// include to show it. Holding the reference is the whole permission.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Control {
	pub word: Word,
	pub reference: Held,
}

/// A reference to another live object, with the word for its kind.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Linked {
	pub kind: Word,
	pub reference: Held,
}

/// The role and the declared word of one reference visible through a share.
pub enum ShownReference<'a> {
	Control(&'a Word),
	Child(&'a Word),
}

/// The numbers a value names, apart by what each reaches. A kind alone says
/// which a number is, so one that names another object is never taken for a
/// control.
#[derive(Debug, Default)]
pub struct Numbers {
	/// The numbers of controls.
	pub controls: Vec<Held>,
	/// The numbers of other live objects.
	pub linked: Vec<Held>,
}

impl Numbers {
	/// Every number named, each once, in rising order.
	pub fn all(mut self) -> Vec<Held> {
		self.controls.append(&mut self.linked);
		self.controls.sort_unstable();
		self.controls.dedup();
		self.controls
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::live::fixtures::word;

	#[test]
	fn control_words_are_a_set_taken_exactly() {
		let both = Controls::new([word("steer"), word("operate")]).unwrap();
		assert_eq!(both, Controls::new([word("operate"), word("steer")]).unwrap());
		assert!(both.includes(&word("steer")) && !both.includes(&word("watch")));
		assert_eq!(Controls::new([word("steer"), word("steer")]), None);
		assert_eq!(Controls::new(["a", "b", "c", "d", "e"].map(word)), None);
		assert_eq!(Controls::none().words(), &[]);
	}

	#[test]
	fn a_detail_and_a_depth_read_back_from_their_words() {
		for detail in [Detail::Outline, Detail::Full] {
			assert_eq!(Detail::named(detail.word()), Some(detail));
		}
		for depth in [Depth::Brief, Depth::Whole] {
			assert_eq!(Depth::named(depth.word()), Some(depth));
		}
		assert_eq!((Detail::named("whole"), Depth::named("full")), (None, None));
	}

	#[test]
	fn a_share_shows_a_control_only_when_it_includes_the_word() {
		let control = Some(Control {
			word: word("steer"),
			reference: Held(7),
		});
		let steer = Share {
			detail: Detail::Outline,
			controls: Controls::new([word("steer")]).unwrap(),
		};
		let watch = Share {
			detail: Detail::Full,
			controls: Controls::none(),
		};
		assert_eq!(steer.control(&control), control);
		assert_eq!(watch.control(&control), None);
	}
}
