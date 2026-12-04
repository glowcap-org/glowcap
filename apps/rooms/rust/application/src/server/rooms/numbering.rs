//! A running server's line-number range and the counters of its dormant
//! registered rooms. Retention of line bodies is independent of this state.
use super::RoomKey;
use crate::{room::message::LineId, server::links::Authority};
use alloc::collections::BTreeMap;
use core::ops::Range;

pub struct LineNumbers {
	range: Range<u64>,
	dormant: BTreeMap<RoomKey, u64>,
}

impl LineNumbers {
	/// A nonempty reservation of exact browser-safe line numbers.
	pub fn new(range: Range<u64>) -> Option<Self> {
		(1 <= range.start && range.start < range.end && range.end <= LineId::MAX + 1).then_some(Self {
			range,
			dormant: BTreeMap::new(),
		})
	}

	pub(super) fn range(&self, room: &RoomKey, kept_next: u64) -> Range<u64> {
		let dormant = self.dormant.get(room).copied().unwrap_or(self.range.start);
		dormant.max(kept_next)..self.range.end
	}

	pub(super) fn room_live(&mut self, room: &RoomKey) {
		self.dormant.remove(room);
	}

	pub(super) fn room_dormant(&mut self, room: RoomKey, next: u64) {
		if next > self.range.start {
			self.dormant.insert(room, next);
		}
	}

	pub(super) fn retain_publications(&mut self, authority: &Authority) {
		self.dormant.retain(|key, _| publication(key, authority));
	}
}

impl Default for LineNumbers {
	fn default() -> Self {
		Self {
			range: 1..LineId::MAX + 1,
			dormant: BTreeMap::new(),
		}
	}
}

/// Registered publications can reopen the same room after its last seat leaves.
pub(super) fn publication(key: &RoomKey, authority: &Authority) -> bool {
	use crate::directory::creation::RecoveryKey;
	let key = key.as_str();
	match key.strip_prefix('#') {
		Some(name) => !RecoveryKey::accepts(name) && authority.room_link_active(name),
		None => RecoveryKey::accepts(key) && (authority.room_link_active(key) || authority.managed_room(key).is_some()),
	}
}
