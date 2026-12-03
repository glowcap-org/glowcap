//! What the tests of the live modules build alike.
use super::{
	Control, Controls, Depth, Detail, Follow, Held, Share,
	terminal::{Size, Terminal},
	transcript::{self, Body, Content, Entry, EntryId, Head, Progress, Voice},
};
use crate::word::Word;
use alloc::{boxed::Box, vec::Vec};

pub fn word(text: &str) -> Word {
	Word::new(text).unwrap()
}
pub fn control(mark: &str, reference: u32) -> Option<Control> {
	Some(Control {
		word: word(mark),
		reference: Held(reference),
	})
}
pub fn controls(words: &[&str]) -> Controls {
	Controls::new(words.iter().map(|text| word(text))).unwrap()
}
pub fn follow(detail: Detail, words: &[&str], depth: Depth) -> Follow {
	Follow {
		share: Share {
			detail,
			controls: controls(words),
		},
		depth,
	}
}
/// A running `cargo test` whose one control is marked "operate".
pub fn terminal(reference: u32) -> Terminal {
	Terminal::new(
		"tests".into(),
		"cargo test".into(),
		Size::DEFAULT,
		control("operate", reference),
	)
	.unwrap()
}
/// The head of a transcript at work, with its stop marked "steer".
pub fn head() -> Head {
	Head {
		title: "fix the flaky test".into(),
		producer: "builder".into(),
		progress: Progress::Working,
		stop: control("steer", 2),
		within: None,
		room_askers: Vec::new(),
	}
}
/// The change that opens an active entry with `body`.
pub fn entry(id: u32, label: &str, body: Body) -> transcript::Change {
	transcript::Change::Open(Box::new(Entry {
		id: EntryId(id),
		label: word(label),
		voice: Voice::Producer,
		said: None,
		title: alloc::format!("{label} {id}"),
		status: transcript::Status::Active,
		outlined: false,
		began: 100,
		ended: None,
		content: Content::Body(body),
	}))
}
