//! Adapter actions and protocol refusals produced by the bridged room.
use super::super::{relay, wire::Notice};
use alloc::vec::Vec;

/// One thing a bridged room asks the adapter to do.
#[derive(Debug)]
pub struct Effects<C, R> {
	pub tells: Vec<(C, R, Notice)>,
	/// Connections whose membership annotation must be recomputed.
	pub presence: Vec<C>,
	/// Inboxes given back on the connection they came from.
	pub releases: Vec<(C, R)>,
	/// The member count a directory lists changed.
	pub count_changed: bool,
	/// What the feed must do for this channel's membership.
	pub relay: Vec<relay::Action>,
	/// Whether a row an operator inventory lists may have changed: a seat
	/// here, its name or its link. False for what is only said and for the
	/// channel's own traffic, so whoever lists them has nothing to read again.
	pub inventory_changed: bool,
}

impl<C, R> Default for Effects<C, R> {
	fn default() -> Self {
		Self {
			tells: Vec::new(),
			presence: Vec::new(),
			releases: Vec::new(),
			count_changed: false,
			relay: Vec::new(),
			inventory_changed: true,
		}
	}
}

impl<C, R> Effects<C, R> {
	/// The effects of what leaves every seat as it was: a line, an away
	/// word, a note to one member, or what the channel was heard to do.
	pub(super) fn said() -> Self {
		Self {
			inventory_changed: false,
			..Self::default()
		}
	}
	pub fn extend(&mut self, other: Self) {
		self.tells.extend(other.tells);
		self.presence.extend(other.presence);
		self.releases.extend(other.releases);
		self.count_changed |= other.count_changed;
		self.relay.extend(other.relay);
		self.inventory_changed |= other.inventory_changed;
	}
}

pub use crate::server::Refusal;
