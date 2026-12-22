//! The record of one turn: a transcript the bot builds from what the agent
//! did. It is the same for every harness. An adapter classifies each line of
//! its harness's output into a [`Step`], and the record gives each step its
//! words and shapes: a label, a title, a body, an identity, a status, and a
//! time. It does no I/O and reads no clock, so the caller passes the
//! milliseconds since the turn began.
//!
//! The record owns one [`Source`] of the transcript kind with no followers,
//! the one a session hosts, so a change is checked and room is made for it by
//! the code that will run on the same change. A change the source refuses is
//! counted in [`Unplaced`] and never queued. A change it accepts is queued for
//! the host to take, and applying every change taken, in order, to a source
//! built from the same head gives the record's own state.
//!
//! A title is a summary a reader scans: the first line of the text it names,
//! flat and cut to the kind's bound, with a path shown without the turn's
//! working directory or the bot's home. The body holds the exact text.
//!
//! A command the turn leaves running opens as a terminal under the
//! transcript, at a number the record gives once, and the record links it
//! from an entry of its own. A task the agent hands to a subagent opens a
//! transcript of the subagent's own the same way ([`subagents`]).
//!
//! What the record hands its host is one queue of [`Out`], so the host opens
//! a subagent's transcript before the entry that links it arrives, and takes
//! every change in the order the steps made them.
use super::harness::{Act, Step};
use pending::Pending;
use prose::{Run, Stream};
use rooms_application::{
	agents::thread,
	live::{
		Control, Held, Linked, Source, terminal, transcript,
		transcript::{Body, Change, Content, Ending, Entry, EntryId, Head, Progress, Refusal, Status, Transcript},
	},
	room::line_ref::LineRef,
	word::Word,
};
use std::collections::VecDeque;
use subagents::Role;
use tools::Slot;

mod label;
mod pending;
mod prose;
mod requests;
mod subagents;
#[cfg(test)]
mod tests;
mod text;
mod tools;

use label::{Label, Words};
pub use text::Places;

/// The word this bot marks every control with: a turn's stop, its requests,
/// a command's terminal, and a session's settings. Only the operator's
/// reference includes it. A member stops, answers, or changes a setting by an
/// act in the conversation, which names its sender.
pub const OPERATE: &str = "operate";

/// The number the head's stop control goes by. A record holds one control,
/// so the number alone names it.
pub const STOP: Held = Held(1);
/// The number the first object opened under a transcript goes by. Numbers
/// under it follow the stop control's, so no number names both.
const FIRST_UNDER: Held = Held(STOP.0 + 1);

/// What a record hands its host, in the order the host takes it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Out {
	/// A change to the record's own transcript.
	Own(Change),
	/// Open `state` under the record's transcript at `number`, as the
	/// transcript of a subagent.
	Open { number: Held, state: Box<Transcript> },
	/// A change to the subagent's transcript opened at `number`.
	Under { number: Held, change: Change },
}

impl Out {
	pub fn settles(&self, id: EntryId) -> bool {
		matches!(self, Self::Own(Change::Settle { id: settled, .. }) if *settled == id)
	}
}

/// The head a record opens with: at work, and holding the control that stops
/// the turn.
fn opening(title: &str, producer: &str) -> Result<Head, Refusal> {
	Ok(Head {
		title: title.to_owned(),
		producer: producer.to_owned(),
		progress: Progress::Working,
		stop: Some(Control {
			word: Word::new(OPERATE).ok_or(Refusal::Text)?,
			reference: STOP,
		}),
		within: None,
		room_askers: Vec::new(),
	})
}

/// The steps a record could not place, for the bot's log. A step that is
/// counted here never changed the transcript.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Unplaced {
	/// A tool use ended that the record never saw begin, or whose key it no
	/// longer holds.
	pub unknown_end: u32,
	/// A tool use that ended a second time.
	pub repeated_end: u32,
	/// A tool use that began under a key still held for another.
	pub repeated_begin: u32,
	/// A tool use whose key was too long to hold, so its end cannot be paired.
	pub long_key: u32,
	/// Items of a checklist past the kind's bound.
	pub cut_items: u32,
	/// Steps that arrived while the queue was full. The transcript did not
	/// take them, and a notice in it says how many where they would stand.
	pub behind: u32,
	/// Steps that arrived after the record closed.
	pub after_close: u32,
	/// Changes the kind refused, and the last reason.
	pub refused: u32,
	pub last_refusal: Option<Refusal>,
}

impl Unplaced {
	fn refuse(&mut self, refusal: Refusal) {
		self.refused = self.refused.saturating_add(1);
		self.last_refusal = Some(refusal);
	}
	/// Whether anything went unplaced.
	pub fn any(&self) -> bool {
		*self != Self::default()
	}
}

pub struct Record {
	source: Source<Transcript>,
	words: Words,
	places: Places,
	/// The identity the next entry takes.
	next: u32,
	/// The tool uses that began, oldest first, held to the entries a
	/// transcript holds so a turn of any length keeps a bounded table.
	keys: VecDeque<(String, Slot)>,
	/// The prose or reasoning entry still growing.
	run: Option<Run>,
	/// The agent's own checklist.
	plan: Option<EntryId>,
	pending: Pending,
	unplaced: Unplaced,
	/// The end of streamed top-level prose that could still become the
	/// no-reply mark.
	held: Option<String>,
	/// Whether the transcript already says the agent chose not to reply.
	declined: bool,
	/// The number the next object opened under the transcript goes by.
	under: Held,
	/// The kind word an entry links a command's terminal by.
	terminal: Word,
	/// The kind word an entry links a subagent's transcript by.
	transcript: Word,
	role: Role,
	/// The control that stops the turn, as the record opened with it, which
	/// an idle turn holds again.
	stop: Option<Control>,
	/// How many of the steps it fell behind on the transcript already says.
	marked: u32,
	/// The requests waiting for an answer, in the order they were asked.
	waiting: Vec<requests::Waiting>,
}

impl Record {
	/// A record for a turn that `asked` began, said as line `said` when the
	/// session numbered it. The title and the producer's name are the head's,
	/// taken exactly or refused. The record opens with the asking as its first
	/// entry, and the progress is working. The head holds the control that
	/// stops the turn, for a share that shows it.
	pub fn new(
		title: &str,
		producer: &str,
		asked: (&str, Option<LineRef>),
		places: Places,
		room_askers: Vec<rooms_application::room::author::Author>,
	) -> Result<Self, Refusal> {
		let head = Head {
			room_askers,
			..opening(title, producer)?
		};
		Self::opened(head, asked, places, Role::Turn(Vec::new()), 0)
	}

	/// A record that opens at `at` with `asked` as its first entry.
	fn opened(
		head: Head,
		(asked, said): (&str, Option<LineRef>),
		places: Places,
		role: Role,
		at: u64,
	) -> Result<Self, Refusal> {
		let mut record = Self {
			stop: head.stop.clone(),
			source: Source::new(Transcript::new(head)?)?,
			words: Words::new().ok_or(Refusal::Text)?,
			places,
			next: 0,
			keys: VecDeque::new(),
			run: None,
			plan: None,
			pending: Pending::default(),
			unplaced: Unplaced::default(),
			held: None,
			declined: false,
			marked: 0,
			waiting: Vec::new(),
			under: FIRST_UNDER,
			terminal: Word::new(terminal::KIND).ok_or(Refusal::Text)?,
			transcript: Word::new(transcript::KIND).ok_or(Refusal::Text)?,
			role,
		};
		record.told(Label::Asked, asked, said, at);
		Ok(record)
	}

	/// Whether the record closed, which counts what it then leaves out.
	fn refuses_closed(&mut self) -> bool {
		let closed = self.source.state().closed();
		if closed {
			self.unplaced.after_close = self.unplaced.after_close.saturating_add(1);
		}
		closed
	}

	/// Take one step. A step is refused whole while the queue is full, and
	/// after the record closed.
	pub fn step(&mut self, step: Step, at: u64) {
		if self.refuses_closed() {
			return;
		}
		if self.pending.full() {
			self.unplaced.behind = self.unplaced.behind.saturating_add(1);
			return;
		}
		self.mark_skipped(at);
		let Step { within, act } = step;
		if let Some(place) = within.as_deref().and_then(|key| self.running(key)) {
			self.delegate(place, act, at);
			return;
		}
		match act {
			Act::Prose(text) => {
				let said = Stream {
					label: Label::Said,
					within,
					message: None,
				};
				self.prose(said, text, at);
			}
			Act::Reasoning { message, text } => {
				let thought = Stream {
					label: Label::Thought,
					within,
					message,
				};
				self.prose(thought, text, at);
			}
			Act::Begin { key, tool } => self.begin(key, tool, at),
			Act::End {
				key,
				failed,
				result,
				cut,
			} => self.end(&key, failed, result, cut, at),
			Act::Plan(items) => self.checklist(items, within.is_none(), at),
			Act::Raw { name, line } => {
				let title = if name.is_empty() { line.clone() } else { name };
				self.whole(Label::Raw, &title, Body::Data(line), at);
			}
			Act::Ask { key, ask } => self.ask(key, ask, at),
			Act::Settled { key, answer } => self.settled(&key, answer, at),
			Act::AgentAvailability { waiting } => self.agent_availability(waiting, at),
			Act::AnswerUnconfirmed { key } => self.answer_unconfirmed(&key, at),
			Act::Unrestored { setting, value } => self.notice(
				&format!("The agent started again and could not set {setting} back to {value}."),
				at,
			),
			Act::QuestionStatus(status) => self.notice(
				match status {
					crate::bot::harness::QuestionStatus::UnscopedInteractionCancelled => {
						"Rooms cancelled an agent request because it did not identify its turn."
					}
					crate::bot::harness::QuestionStatus::WaitingForAsker => "Waiting for the asker to reconnect.",
					crate::bot::harness::QuestionStatus::AskerPresenceUnavailable => {
						"The asker’s connection status is unavailable. The question remains open."
					}
					crate::bot::harness::QuestionStatus::AskerReturned => "The asker reconnected.",
					crate::bot::harness::QuestionStatus::AskerDidNotReturn => {
						"The asker did not reconnect before the question expired."
					}
					crate::bot::harness::QuestionStatus::Expired => {
						"The question expired. Send a new message to continue."
					}
				},
				at,
			),
		}
	}

	fn agent_availability(&mut self, waiting: bool, at: u64) {
		let (progress, message) = if waiting {
			(Progress::Waiting, "Waiting for the agent to become available.")
		} else {
			(Progress::Working, "The agent is available and starting this turn.")
		};
		let current = self.source.state().head().progress;
		if matches!(current, Progress::Working | Progress::Waiting) && current != progress {
			self.notice(message, at);
			self.apply(Change::Progress(progress));
		}
	}

	/// Say something the harness did not: a retry, a limit, a compaction, in
	/// the bot's words.
	pub fn notice(&mut self, notice: &str, at: u64) {
		self.told(Label::Notice, notice, None, at);
	}

	/// Say that `asked` was said to the agent while it worked, as line `said`
	/// when the session numbered it.
	pub fn asked(&mut self, asked: &str, said: Option<LineRef>, at: u64) {
		self.told(Label::Asked, asked, said, at);
	}

	/// An entry that is whole when it opens, unless the record closed.
	fn told(&mut self, label: Label, text: &str, said: Option<LineRef>, at: u64) {
		if self.refuses_closed() {
			return;
		}
		self.mark_skipped(at);
		self.end_run(at);
		let title = text::title(text).text;
		self.open_said(
			label,
			title,
			Body::Text(text.to_owned()),
			(Status::Done, false),
			said,
			at,
		);
	}

	/// The number the next object opened under the transcript goes by, or
	/// none once every number was given. Each number is given once.
	pub fn reserve(&mut self) -> Option<Held> {
		let number = self.under;
		self.under = Held(number.0.checked_add(1)?);
		Some(number)
	}

	/// Say that the turn left the command its agent named `name` running as
	/// the terminal opened under `terminal`, in an entry that opens it.
	/// Whether the transcript took the entry: a closed record takes nothing.
	pub fn command(&mut self, name: &str, terminal: Held, at: u64) -> bool {
		if self.refuses_closed() {
			return false;
		}
		self.mark_skipped(at);
		self.end_run(at);
		let linked = Linked {
			kind: self.terminal.clone(),
			reference: terminal,
		};
		let title = text::title(name).text;
		self.open(Label::Command, title, Body::Child(linked), Status::Done, false, at)
			.is_some()
	}

	/// Name the thread the turn runs on, which the transcript links at
	/// `number`. Whether the transcript took it: a closed record takes nothing.
	pub fn thread(&mut self, number: Held) -> bool {
		if self.refuses_closed() {
			return false;
		}
		let Some(kind) = Word::new(thread::KIND) else {
			return false;
		};
		self.apply(Change::Within(Some(Linked {
			kind,
			reference: number,
		})))
	}

	/// Keep the local head aligned when the direct move clears the hosted link.
	pub fn detach_thread(&mut self) {
		// The feed orders and sends this change before sharing the new watch.
		let _ = self.source.change(Change::Within(None), &mut Vec::new());
	}

	/// The title a turn asked `asked` takes: its first line, flat and cut to
	/// the kind's bound.
	pub fn titled(asked: &str) -> String {
		text::title(asked).text
	}

	/// Say that a run failed for `reason` and the turn tries again. The
	/// tool uses, subagents, and waiting requests of the failed run ended with
	/// it.
	pub fn retrying(&mut self, reason: &str, at: u64) {
		self.end_run(at);
		self.abandon(at);
		self.decline_waiting(at);
		self.mark_waiting();
		self.notice(&text::retrying(reason), at);
	}

	/// Whether the control numbered `control` still stops the turn.
	pub fn stops(&self, control: Held) -> bool {
		let stop = &self.source.state().head().stop;
		stop.as_ref().is_some_and(|stop| stop.reference == control)
	}

	/// Take the stop control away, once nothing stops the turn any more.
	pub fn past_stopping(&mut self) {
		if self.source.state().head().stop.is_some() {
			self.apply(Change::Stop(None));
		}
	}

	/// Say once that the agent chose not to reply.
	pub fn declined(&mut self, at: u64) {
		if self.declined || self.source.state().closed() {
			return;
		}
		self.declined = true;
		self.notice(&text::declined(), at);
	}

	/// End the turn. Every entry still open is settled first, done when the turn
	/// is and failed otherwise, so a closed record never shows a step as
	/// running. Closing is never refused for a full queue.
	pub fn close(&mut self, ending: Ending, at: u64) {
		if self.source.state().closed() {
			return;
		}
		self.settle_all(ending, at);
		self.apply(Change::Progress(Progress::Closed(ending)));
	}

	/// The turn's own work is done and a command it left running still
	/// runs: every entry still open is settled done, as a close would, and
	/// the record holds the turn's stop again, which now stops those
	/// commands, until [`Record::close`].
	pub fn idle(&mut self, at: u64) {
		if !matches!(
			self.source.state().head().progress,
			Progress::Working | Progress::Waiting
		) {
			return;
		}
		self.settle_all(Ending::Done, at);
		// The stop goes back before the progress turns idle, so no reader
		// sees an idle turn without it.
		self.apply(Change::Stop(self.stop.clone()));
		self.apply(Change::Progress(Progress::Idle));
	}

	/// Settle every entry still open, done when the turn is and failed
	/// otherwise, so no step reads as running once the turn's own work is over.
	fn settle_all(&mut self, ending: Ending, at: u64) {
		self.mark_skipped(at);
		self.end_run(at);
		self.close_subagents(ending, at);
		self.decline_waiting(at);
		let status = settled(ending);
		let open: Vec<EntryId> = self
			.source
			.state()
			.entries()
			.iter()
			.filter(|entry| !entry.status.settled())
			.map(|entry| entry.id)
			.collect();
		for id in open {
			self.apply(Change::Move { id, status, at });
		}
	}

	/// What the record handed on since the last call, in order. Applying its
	/// own changes to a source built from the record's head, after every call
	/// before this one, gives [`Record::transcript`].
	pub fn take(&mut self) -> Vec<Out> {
		self.pending.take()
	}

	pub fn transcript(&self) -> &Transcript {
		self.source.state()
	}

	pub fn unplaced(&self) -> &Unplaced {
		&self.unplaced
	}

	/// Say in the transcript how many steps went unrecorded since it last said
	/// so, so a reader sees where the record has a gap.
	fn mark_skipped(&mut self, at: u64) {
		let skipped = self.unplaced.behind.saturating_sub(self.marked);
		if skipped == 0 {
			return;
		}
		self.marked = self.unplaced.behind;
		let said = text::skipped(skipped);
		self.whole(Label::Notice, &said, Body::Text(said.clone()), at);
	}

	/// Open an entry that is whole and done when it opens, after ending any
	/// prose still growing. Its title is the first line of `titled`.
	fn whole(&mut self, label: Label, titled: &str, body: Body, at: u64) {
		self.end_run(at);
		let title = text::title(titled).text;
		self.open(label, title, body, Status::Done, false, at);
	}

	/// Send `change` to the record's own source, and queue it when the source
	/// takes it.
	fn send(&mut self, change: Change) -> Result<(), Refusal> {
		self.source.change(change.clone(), &mut Vec::new())?;
		self.pending.push(Out::Own(change));
		Ok(())
	}

	/// [`Record::send`], counting a refusal. Whether the change was taken.
	fn apply(&mut self, change: Change) -> bool {
		match self.send(change) {
			Ok(()) => true,
			Err(refusal) => {
				self.unplaced.refuse(refusal);
				false
			}
		}
	}

	/// Open an entry with `body`. A body the kind will not hold, for its size or
	/// for a path or item that is not plain text, opens empty and is trimmed,
	/// which is how the kind says a body was dropped. The identity when the
	/// entry opened.
	fn open(
		&mut self,
		label: Label,
		title: String,
		body: Body,
		status: Status,
		outlined: bool,
		at: u64,
	) -> Option<EntryId> {
		self.open_said(label, title, body, (status, outlined), None, at)
	}

	/// [`Record::open`] for an entry a person said as line `said`.
	fn open_said(
		&mut self,
		label: Label,
		title: String,
		body: Body,
		(status, outlined): (Status, bool),
		said: Option<LineRef>,
		at: u64,
	) -> Option<EntryId> {
		let id = EntryId(self.next);
		let word = self.words.of(label).clone();
		let entry = |body| {
			Change::Open(Box::new(Entry {
				id,
				label: word.clone(),
				voice: label.voice(),
				said: said.clone(),
				title: title.clone(),
				status,
				outlined,
				began: at,
				ended: status.settled().then_some(at),
				content: Content::Body(body),
			}))
		};
		match self.send(entry(body)) {
			Ok(()) => {}
			Err(Refusal::Size | Refusal::Text) => {
				// A link holds no text, so the transcript refuses it for
				// neither reason.
				if !self.apply(entry(label.empty()?)) {
					return None;
				}
				self.apply(Change::Trim { id });
			}
			Err(refusal) => {
				self.unplaced.refuse(refusal);
				return None;
			}
		}
		self.next = id.0.saturating_add(1);
		Some(id)
	}

	fn settle(&mut self, id: EntryId, status: Status, at: u64) {
		self.apply(Change::Move { id, status, at });
	}

	/// The body of an entry, when the transcript still holds it.
	fn body(&self, id: EntryId) -> Option<&Body> {
		match &self.source.state().entry(id)?.content {
			Content::Body(body) => Some(body),
			Content::Withheld | Content::Trimmed => None,
		}
	}
}

/// The status an entry still open settles with when its work ends with
/// `ending`: done when the work is, and failed otherwise.
fn settled(ending: Ending) -> Status {
	match ending {
		Ending::Done => Status::Done,
		Ending::Stopped | Ending::Failed | Ending::Lost => Status::Failed,
	}
}
