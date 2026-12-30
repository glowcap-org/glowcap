//! The IRC identity a member chose, kept while they are away. A page that
//! reloads returns on a new connection, so without this it would link again
//! under the Rooms name. Only a peer the server proved has an entry, and
//! only the server's memory holds one, because it can carry a password.
use super::super::{model::network_key, registration::SaslPlain};
use alloc::{collections::VecDeque, string::String};

/// Choices one server keeps. The one longest unused is forgotten to make room.
pub const MAX_KEPT: usize = 256;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Choice {
	pub irc_nick: String,
	pub enabled: bool,
	pub sasl: Option<SaslPlain>,
}

#[derive(Debug)]
struct Entry {
	member: String,
	network: String,
	choice: Choice,
}

#[derive(Debug, Default)]
pub(super) struct Kept(VecDeque<Entry>);

impl Kept {
	/// What `member` chose here, which counts as using it.
	pub fn recall(&mut self, member: &str, network: &str) -> Option<&Choice> {
		let network = network_key(network);
		let at = self
			.0
			.iter()
			.position(|entry| entry.member == member && entry.network == network)?;
		let entry = self.0.remove(at)?;
		self.0.push_back(entry);
		self.0.back().map(|entry| &entry.choice)
	}
	pub fn put(&mut self, member: &str, network: &str, choice: Choice) {
		self.forget(member, network);
		if self.0.len() == MAX_KEPT {
			self.0.pop_front();
		}
		self.0.push_back(Entry {
			member: member.into(),
			network: network_key(network),
			choice,
		});
	}
	fn forget(&mut self, member: &str, network: &str) {
		let network = network_key(network);
		self.0
			.retain(|entry| entry.member != member || entry.network != network);
	}
	/// A closed network's name may be opened again for another host, which
	/// must not receive a password given for this one.
	pub fn close(&mut self, network: &str) {
		let network = network_key(network);
		self.0.retain(|entry| entry.network != network);
	}
}
