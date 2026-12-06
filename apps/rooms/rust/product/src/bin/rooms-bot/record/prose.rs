//! Prose and reasoning. A harness that streams sends text in pieces, and
//! consecutive pieces of one kind grow one entry. A harness that does not
//! sends each message whole, and each opens an entry that is already done.
//! Text one body cannot hold continues in a new entry of the same label.
use super::{Label, Record, subagents::Role, text};
use crate::bot::reply::{self, NO_REPLY};
use rooms_application::live::transcript::{Body, Change, EntryId, MAX_BODY_BYTES, Refusal, Status};

/// The entry streamed prose is growing.
pub struct Run {
	id: EntryId,
	label: Label,
	within: Option<String>,
	/// Whether the entry's title still follows its text.
	following: bool,
}

impl Record {
	/// Take prose or reasoning. `delta` says whether `text` is more of the
	/// entry that is growing or a whole message.
	pub(super) fn prose(&mut self, label: Label, within: Option<String>, text: String, delta: bool, at: u64) {
		if text.is_empty() {
			return;
		}
		if label == Label::Said && within.is_none() && !matches!(self.role, Role::Subagent) {
			self.said(text, delta, at);
		} else {
			self.grow(label, within, text, delta, at);
		}
	}

	/// The one rule for the no-reply mark. Top-level prose that ends with the
	/// mark, whatever space follows it, keeps what it says before the mark as
	/// a said entry, and the mark becomes a notice. Streamed prose holds back
	/// the end that could still become the mark, at most twice the mark's
	/// length with its space, until it is the mark or is not.
	fn said(&mut self, text: String, delta: bool, at: u64) {
		let whole = match self.held.take() {
			Some(held) => held + &text,
			None => text,
		};
		if !delta {
			let Some(before) = reply::before_no_reply(&whole) else {
				self.grow(Label::Said, None, whole, false, at);
				return;
			};
			let before = before.trim_end();
			if !before.is_empty() {
				self.grow(Label::Said, None, before.to_owned(), false, at);
			}
			self.declined(at);
			return;
		}
		let (before, end) = whole.split_at(mark_start(&whole));
		if !before.is_empty() {
			self.grow(Label::Said, None, before.to_owned(), true, at);
		}
		if !end.is_empty() {
			self.held = Some(end.to_owned());
		}
	}

	/// Settle what the mark rule held: the mark is a notice, anything else
	/// was prose all along. The next step that ends the prose releases it,
	/// and so does the end of the stream.
	pub fn release_held(&mut self, at: u64) {
		let Some(held) = self.held.take() else { return };
		if held.trim() == NO_REPLY {
			self.declined(at);
		} else if !held.trim().is_empty() {
			self.grow(Label::Said, None, held, true, at);
		}
	}

	/// Grow the running entry with `text`, or open the next.
	fn grow(&mut self, label: Label, within: Option<String>, text: String, delta: bool, at: u64) {
		let growing = self
			.run
			.as_ref()
			.filter(|run| delta && run.label == label && run.within == within)
			.map(|run| run.id);
		let Some(id) = growing else {
			self.end_run(at);
			self.run = self.start(label, within, &text, delta, at);
			return;
		};
		match self.send(Change::Append { id, text: text.clone() }) {
			Ok(()) => self.retitle(id, true),
			Err(Refusal::Size) => {
				self.end_run(at);
				self.run = self.start(label, within, &text, true, at);
			}
			Err(refusal) => self.unplaced.refuse(refusal),
		}
	}

	/// End the entry the run is growing as done.
	pub(super) fn end_run(&mut self, at: u64) {
		self.release_held(at);
		if let Some(id) = self.run.as_ref().map(|run| run.id) {
			self.retitle(id, false);
		}
		if let Some(run) = self.run.take() {
			self.settle(run.id, Status::Done, at);
		}
	}

	/// Open entries for `text` in pieces one body holds. Each opens done, but
	/// the last opens active when the text is `growing`, and it is the run.
	fn start(&mut self, label: Label, within: Option<String>, text: &str, growing: bool, at: u64) -> Option<Run> {
		let outlined = label.outlined() && within.is_none();
		let mut rest = text;
		loop {
			let cut = match rest.floor_char_boundary(MAX_BODY_BYTES) {
				0 => rest.len(),
				cut => cut,
			};
			let (piece, tail) = rest.split_at(cut);
			let title = text::title(piece);
			let last = tail.is_empty();
			let status = if last && growing { Status::Active } else { Status::Done };
			let id = self.open(label, title.text, Body::Text(piece.to_owned()), status, outlined, at)?;
			if last {
				return growing.then_some(Run {
					id,
					label,
					within,
					following: !title.settled,
				});
			}
			rest = tail;
		}
	}

	/// Follow the body with the entry's title while the first line is open.
	/// Streamed text waits for the line to end, so one entry costs one retitle
	/// and the appends stay joinable.
	fn retitle(&mut self, id: EntryId, streamed: bool) {
		if !self.run.as_ref().is_some_and(|run| run.id == id && run.following) {
			return;
		}
		let Some(Body::Text(body)) = self.body(id) else { return };
		let title = text::title(body);
		if streamed && !title.settled {
			return;
		}
		let following = !title.settled;
		let differs = self
			.source
			.state()
			.entry(id)
			.is_some_and(|entry| entry.title != title.text);
		if let Some(run) = self.run.as_mut() {
			run.following = following;
		}
		if differs {
			self.apply(Change::Retitle { id, title: title.text });
		}
	}
}

/// Where the end of streamed prose that could still become the no-reply mark
/// starts: the mark or a front of it, then only space, or only space. The
/// text's length when no end could, or when that end runs past twice the
/// mark's length.
fn mark_start(text: &str) -> usize {
	let core = text.trim_end();
	let front = (0..=NO_REPLY.len())
		.rev()
		.find(|&k| (k > 0 || core.is_empty()) && NO_REPLY.get(..k).is_some_and(|front| core.ends_with(front)));
	match front {
		Some(k) if text.len() - core.len() + k <= 2 * NO_REPLY.len() => core.len() - k,
		_ => text.len(),
	}
}
