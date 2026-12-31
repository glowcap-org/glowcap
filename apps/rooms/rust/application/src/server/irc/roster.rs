//! The names present on the IRC side of a bridged room.
//!
//! Two rosters meet in a bridged room and only one of them is this: the
//! Rooms members are the bridge's own table, and these are the people on the
//! channel who have no Rooms membership at all. They stay apart because they
//! have different lifetimes: an IRC roster is scoped to one IRC connection
//! and dropped whole when that connection ends, while a Rooms member
//! outlives it. Every change answers with what happened and the room says
//! it, because a line about somebody joining is the room's voice.
use super::{protocol::fold, seat::PREFIX};
use crate::room::inbox::nick_refusal;
use alloc::{collections::BTreeMap, string::String, vec::Vec};

/// How many IRC names one bridged room lists. A larger channel is bridged all
/// the same and its other names go unlisted, because a roster crosses the wire
/// whole.
pub(crate) const ROSTER_LIMIT: usize = 256;

/// How an IRC nick is written as a name in the room's own namespace. A name
/// Rooms cannot hold answers `None` rather than a shorter one, because
/// shortening merges identities.
pub fn display_nick(nick: &str) -> Option<String> {
	let display = alloc::format!("{PREFIX}{nick}");
	nick_refusal(&display).is_none().then_some(display)
}

/// What became of a name the channel holds.
#[derive(Debug, PartialEq, Eq)]
pub enum Added {
	/// It is listed now, under this name.
	Listed(String),
	/// It was listed already.
	Held,
	/// It is on the channel and not listed: Rooms cannot hold the name, or the
	/// roster is full.
	Unlisted,
}

#[derive(Debug, Default)]
pub struct Roster {
	nicks: BTreeMap<String, String>,
}

impl Roster {
	pub fn len(&self) -> usize {
		self.nicks.len()
	}
	pub fn is_empty(&self) -> bool {
		self.nicks.is_empty()
	}
	/// Every name, as written.
	pub fn names(&self) -> impl Iterator<Item = &str> {
		self.nicks.values().map(String::as_str)
	}
	/// Take one name.
	pub fn add(&mut self, nick: &str) -> Added {
		let Some(display) = display_nick(nick) else {
			return Added::Unlisted;
		};
		let folded = fold(&display);
		if self.nicks.contains_key(&folded) {
			return Added::Held;
		}
		if self.nicks.len() >= ROSTER_LIMIT {
			return Added::Unlisted;
		}
		self.nicks.insert(folded, display.clone());
		Added::Listed(display)
	}
	/// Drop one name, answering it as it was shown, or `None` when this
	/// roster never had it.
	pub fn remove(&mut self, nick: &str) -> Option<String> {
		let display = display_nick(nick)?;
		self.nicks.remove(&fold(&display))
	}
	/// One name becoming another: both halves, so the room can say a rename
	/// as the departure and arrival every client draws. `None` when this
	/// roster does not hold the old name.
	pub fn rename(&mut self, from: &str, to: &str) -> Option<(String, Added)> {
		let was = self.remove(from)?;
		Some((was, self.add(to)))
	}
	/// Forget everybody. Answers whether there was anybody, so a connection
	/// ending twice does not announce an empty roster twice.
	pub fn clear(&mut self) -> bool {
		if self.nicks.is_empty() {
			return false;
		}
		self.nicks.clear();
		true
	}
	pub fn sorted_names(&self) -> Vec<String> {
		let mut names: Vec<String> = self.names().map(String::from).collect();
		names.sort();
		names
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::room::inbox::MAX_NICK;

	#[test]
	fn names_are_prefixed_folded_and_bounded() {
		let mut roster = Roster::default();
		assert_eq!(roster.add("Alice"), Added::Listed("irc/Alice".into()));
		assert_eq!(roster.add("alice"), Added::Held);
		assert_eq!(
			roster.rename("ALICE", "bob"),
			Some(("irc/Alice".into(), Added::Listed("irc/bob".into())))
		);
		assert_eq!(roster.remove("Bob").as_deref(), Some("irc/bob"));
		assert!(roster.remove("nobody").is_none());
		assert_eq!(roster.add(&"x".repeat(MAX_NICK)), Added::Unlisted);
		assert!(!roster.clear());
		roster.add("c");
		assert_eq!(
			roster.rename("c", &"x".repeat(MAX_NICK)),
			Some(("irc/c".into(), Added::Unlisted))
		);
		assert!(roster.is_empty(), "the old name left with the rename");
		roster.add("c");
		assert!(roster.clear());
	}

	#[test]
	fn the_roster_lists_no_name_past_its_limit() {
		let mut roster = Roster::default();
		for at in 0..ROSTER_LIMIT {
			roster.add(&alloc::format!("n{at}"));
		}
		assert_eq!(roster.add("one-more"), Added::Unlisted);
		assert_eq!(roster.add("n0"), Added::Held);
	}
}
