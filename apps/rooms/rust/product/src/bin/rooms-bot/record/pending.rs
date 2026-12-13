//! What a record has handed on and its host has not taken.
use super::Out;
use rooms_application::live::{
	Held,
	transcript::{Change, EntryId, MAX_BYTES},
};

/// The most weight a queue holds before the record stops taking steps. It is
/// the bytes a transcript holds in its bodies, so a queue this long has
/// outgrown anything a copy keeps, and a host that has not taken it by then
/// is not keeping up.
pub const MAX_PENDING: usize = MAX_BYTES;

/// What a change outside its text costs a queue: its identity, its tag, and
/// the entry it names.
const OVERHEAD: usize = 64;

#[derive(Default)]
pub struct Pending {
	outs: Vec<Out>,
	weight: usize,
}

impl Pending {
	/// Queue `out`. More text for the entry the last change already grows
	/// joins that change, because applying the two in order and applying their
	/// join leave the same state.
	pub fn push(&mut self, mut out: Out) {
		if let Some((place, id, text)) = appended(&mut out)
			&& let Some((last_place, last_id, joined)) = self.outs.last_mut().and_then(appended)
			&& (last_place, last_id) == (place, id)
		{
			self.weight += text.len();
			joined.push_str(text);
			return;
		}
		self.weight += weight(&out);
		self.outs.push(out);
	}
	/// Where the next push lands, for [`Pending::insert`].
	pub fn mark(&self) -> usize {
		self.outs.len()
	}
	/// Queue `out` before everything pushed since `mark`.
	pub fn insert(&mut self, mark: usize, out: Out) {
		self.weight += weight(&out);
		self.outs.insert(mark, out);
	}
	/// The opening already includes this settlement.
	pub fn fold_settlement(&mut self, id: EntryId) {
		if let Some(at) = self.outs.iter().position(|out| out.settles(id)) {
			self.weight -= weight(&self.outs.remove(at));
		}
	}

	/// Whether the queue holds as much as it may before the record refuses a
	/// step.
	pub fn full(&self) -> bool {
		self.weight >= MAX_PENDING
	}
	/// Everything queued, in order.
	pub fn take(&mut self) -> Vec<Out> {
		self.weight = 0;
		std::mem::take(&mut self.outs)
	}
}

/// The transcript and entry an appending change grows, with its text: none
/// for the record's own transcript, or a subagent's number.
fn appended(out: &mut Out) -> Option<(Option<Held>, EntryId, &mut String)> {
	match out {
		Out::Own(Change::Append { id, text }) => Some((None, *id, text)),
		Out::Under {
			number,
			change: Change::Append { id, text },
		} => Some((Some(*number), *id, text)),
		_ => None,
	}
}

/// The bytes a queued change holds, and a fixed cost for the rest of it.
fn weight(out: &Out) -> usize {
	let change = match out {
		Out::Own(change) | Out::Under { change, .. } => change,
		Out::Open { state, .. } => return OVERHEAD + state.head().title.len() + state.bytes(),
	};
	OVERHEAD
		+ match change {
			Change::Open(entry) => entry.title.len() + entry.content.bytes(),
			Change::Append { text, .. } => text.len(),
			Change::Rewrite { body, .. } => body.bytes(),
			Change::Retitle { title, .. } | Change::Title(title) => title.len(),
			Change::Progress(_)
			| Change::Stop(_)
			| Change::Within(_)
			| Change::Move { .. }
			| Change::Settle { .. }
			| Change::Trim { .. }
			| Change::Forget { .. } => 0,
		}
}
