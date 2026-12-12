//! A transcript as it travels: the most bytes one send takes, and the
//! references a state and a change name.
use super::{
	Body, Change, Content, Entry, MAX_BODY_BYTES, MAX_BYTES, MAX_ENTRIES, MAX_ITEMS, MAX_PRODUCER_BYTES,
	MAX_TITLE_BYTES, Transcript,
};
use crate::live::{Control, Numbers, plain::JSON_COST as LINE_COST};

/// The most bytes one byte of a body takes written as JSON text: a control
/// character is six.
const BODY_COST: usize = 6;
/// The bytes of an entry that are neither its title nor text its body
/// counts: the names, the numbers, and the widest body's shape, a list of
/// `MAX_ITEMS`.
pub(super) const ENTRY_FRAME_BYTES: usize = 512 + MAX_ITEMS * 32;
/// The same for everything outside the entries.
pub(super) const HEAD_FRAME_BYTES: usize = 512 + super::MAX_ROOM_ASKERS * (crate::room::author::CHARS + 3);

/// The most bytes one send of a transcript takes. A whole snapshot at every
/// bound is the largest. A step is one change and the room made for it,
/// which is less.
pub(super) const MAX_SENT_BYTES: usize = BODY_COST * MAX_BYTES
	+ MAX_ENTRIES * (LINE_COST * MAX_TITLE_BYTES + ENTRY_FRAME_BYTES)
	+ LINE_COST * (MAX_TITLE_BYTES + MAX_PRODUCER_BYTES)
	+ HEAD_FRAME_BYTES;

/// The most bytes one change takes: one entry with every bound full, its
/// body all control characters, which every other change fits within.
pub(super) const MAX_CHANGE_BYTES: usize = BODY_COST * MAX_BODY_BYTES + LINE_COST * MAX_TITLE_BYTES + ENTRY_FRAME_BYTES;

/// The reference a head's stop names.
fn stop(stop: &Option<Control>, out: &mut Numbers) {
	out.controls.extend(stop.as_ref().map(|control| control.reference));
}

impl Body {
	fn held(&self, out: &mut Numbers) {
		match self {
			Self::Request(request) => out
				.controls
				.extend(request.control.as_ref().map(|control| control.reference)),
			Self::Child(linked) => out.linked.push(linked.reference),
			Self::Text(_) | Self::Diff { .. } | Self::Exchange { .. } | Self::List(_) | Self::Data(_) => {}
		}
	}
}

impl Entry {
	fn held(&self, out: &mut Numbers) {
		if let Content::Body(body) = &self.content {
			body.held(out);
		}
	}
}

impl Transcript {
	pub(super) fn held(&self, out: &mut Numbers) {
		stop(&self.head.stop, out);
		out.linked
			.extend(self.head.within.as_ref().map(|within| within.reference));
		self.entries.iter().for_each(|entry| entry.held(out));
	}
}

impl Change {
	pub(super) fn held(&self, out: &mut Numbers) {
		match self {
			Self::Stop(control) => stop(control, out),
			Self::Within(within) => out.linked.extend(within.iter().map(|link| link.reference)),
			Self::Open(entry) => entry.held(out),
			Self::Rewrite { body, .. } => body.held(out),
			Self::Title(_)
			| Self::Progress(_)
			| Self::Append { .. }
			| Self::Retitle { .. }
			| Self::Move { .. }
			| Self::Settle { .. }
			| Self::Trim { .. }
			| Self::Forget { .. } => {}
		}
	}
}
