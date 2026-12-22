//! Prose and reasoning. A harness sends text in pieces, and consecutive
//! pieces of one kind and one message grow one entry. Text one body cannot
//! hold continues in a new entry of the same label.
use super::{Label, Record, subagents::Role, text};
use crate::bot::reply::NO_REPLY;
use rooms_application::live::transcript::{Body, Change, EntryId, MAX_BODY_BYTES, Refusal, Status};

/// The text one entry grows with: pieces of one label, from one place, in
/// one message.
#[derive(PartialEq)]
pub struct Stream {
	pub label: Label,
	/// The step the text was written within, when it names one.
	pub within: Option<String>,
	/// The message the text belongs to, when its harness named one.
	pub message: Option<String>,
}

impl Stream {
	/// What the agent says for itself, in no message its harness named.
	const SAID: Self = Self {
		label: Label::Said,
		within: None,
		message: None,
	};
}

/// The entry streamed prose is growing.
pub struct Run {
	id: EntryId,
	stream: Stream,
	/// Whether the entry's title still follows its text.
	following: bool,
}

impl Record {
	/// Take a piece of prose or reasoning.
	pub(super) fn prose(&mut self, stream: Stream, text: String, at: u64) {
		if text.is_empty() {
			return;
		}
		if stream == Stream::SAID && !matches!(self.role, Role::Subagent) {
			self.said(text, at);
		} else {
			self.grow(stream, text, at);
		}
	}

	/// The one rule for the no-reply mark. Top-level prose that ends with the
	/// mark, whatever space follows it, keeps what it says before the mark as
	/// a said entry, and the mark becomes a notice. The record holds back the
	/// end that could still become the mark, at most twice the mark's length
	/// with its space, until it is the mark or is not.
	fn said(&mut self, text: String, at: u64) {
		let whole = match self.held.take() {
			Some(held) => held + &text,
			None => text,
		};
		let (before, end) = whole.split_at(mark_start(&whole));
		if !before.is_empty() {
			self.grow(Stream::SAID, before.to_owned(), at);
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
			self.grow(Stream::SAID, held, at);
		}
	}

	/// Grow the running entry with `text`, or open the next.
	fn grow(&mut self, stream: Stream, text: String, at: u64) {
		let growing = self.run.as_ref().filter(|run| run.stream == stream).map(|run| run.id);
		let Some(id) = growing else {
			self.end_run(at);
			self.run = opening(&text).and_then(|text| self.start(stream, text, at));
			return;
		};
		match self.send(Change::Append { id, text: text.clone() }) {
			Ok(()) => self.retitle(id, true),
			Err(Refusal::Size) => {
				self.end_run(at);
				self.run = self.start(stream, &text, at);
			}
			Err(refusal) => self.unplaced.refuse(refusal),
		}
	}

	/// Say `text` in as many entries as hold it. A `cut` text is part of what
	/// was said, so its last entry shows as trimmed in place of its text.
	pub(super) fn say(&mut self, text: &str, cut: bool, at: u64) {
		self.end_run(at);
		self.run = self.start(Stream::SAID, text, at);
		let last = self.run.as_ref().map(|run| run.id);
		self.end_run(at);
		if let Some(id) = last.filter(|_| cut) {
			self.apply(Change::Trim { id });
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

	/// Open entries for `text` in pieces one body holds, every byte of it.
	/// Each opens done, but the last opens active, and it is the run.
	fn start(&mut self, stream: Stream, text: &str, at: u64) -> Option<Run> {
		let label = stream.label;
		let outlined = label.outlined() && stream.within.is_none();
		let mut rest = text;
		if rest.is_empty() {
			return None;
		}
		loop {
			let cut = match rest.floor_char_boundary(MAX_BODY_BYTES) {
				0 => rest.len(),
				cut => cut,
			};
			let (piece, tail) = rest.split_at(cut);
			let title = text::title(piece);
			let last = tail.is_empty();
			let status = if last { Status::Active } else { Status::Done };
			let id = self.open(label, title.text, Body::Text(piece.to_owned()), status, outlined, at)?;
			if last {
				return Some(Run {
					id,
					stream,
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

/// Where a new entry for `text` opens. An entry holds something to read, so
/// it opens at the first line that is not blank, with that line's indent,
/// and space alone opens nothing.
fn opening(text: &str) -> Option<&str> {
	let mut rest = text;
	while let Some((line, tail)) = rest.split_once('\n')
		&& line.trim().is_empty()
	{
		rest = tail;
	}
	(!rest.trim().is_empty()).then_some(rest)
}

/// Where the end of streamed prose that could still become the no-reply mark
/// starts: the mark or a front of it, then only space, or only space. The
/// text's length when no end could, or when that end runs past twice the
/// mark's length.
fn mark_start(text: &str) -> usize {
	let bound = 2 * NO_REPLY.len();
	let core = text.trim_end();
	let front = (0..=NO_REPLY.len())
		.rev()
		.find(|&k| (k > 0 || core.is_empty()) && NO_REPLY.get(..k).is_some_and(|front| core.ends_with(front)));
	match front {
		Some(k) if text.len() - core.len() + k <= bound => core.len() - k,
		_ => text.len(),
	}
}
