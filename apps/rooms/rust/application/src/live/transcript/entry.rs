//! One entry of a transcript: what it is called, how far it has got, and a
//! body in one of the forms a reader can draw.
use super::{
	MAX_ANSWER_BYTES, MAX_BODY_BYTES, MAX_CHOICES, MAX_ITEMS, MAX_PATH_BYTES, MAX_TITLE_BYTES, Refusal, plain,
};
use crate::{
	live::{Control, Linked},
	room::line_ref::LineRef,
	word::Word,
};
use alloc::{string::String, vec::Vec};
use serde::{Deserialize, Serialize};

/// An entry's identity within its transcript. A producer hands them out in
/// rising order, so a later entry always has a larger one.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct EntryId(pub u32);

/// How far an entry has got. It only moves forward, and the last three are
/// where it stops.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Status {
	Pending,
	Active,
	Done,
	Failed,
	Declined,
}
impl Status {
	pub const ALL: [Self; 5] = [Self::Pending, Self::Active, Self::Done, Self::Failed, Self::Declined];
	/// The word a copy's state says for this status.
	pub const fn word(self) -> &'static str {
		match self {
			Self::Pending => "pending",
			Self::Active => "active",
			Self::Done => "done",
			Self::Failed => "failed",
			Self::Declined => "declined",
		}
	}
	pub const fn settled(self) -> bool {
		self.rank() == Self::SETTLED
	}
	const SETTLED: u8 = 2;
	/// How far along a status is. A status only moves to a later one.
	pub(super) const fn rank(self) -> u8 {
		match self {
			Self::Pending => 0,
			Self::Active => 1,
			Self::Done | Self::Failed | Self::Declined => Self::SETTLED,
		}
	}
}

/// Whose words an entry holds: the producer's own, or what a person said
/// to the work, such as the ask that began it or a word sent while it ran.
/// A reader draws a person's words as a message.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Voice {
	Producer,
	Person,
}
impl Voice {
	pub const ALL: [Self; 2] = [Self::Producer, Self::Person];
	/// The word a copy's state says for this voice.
	pub const fn word(self) -> &'static str {
		match self {
			Self::Producer => "producer",
			Self::Person => "person",
		}
	}
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ItemState {
	Pending,
	Active,
	Done,
}
impl ItemState {
	pub const ALL: [Self; 3] = [Self::Pending, Self::Active, Self::Done];
	/// The word a copy's state says for this item state.
	pub const fn word(self) -> &'static str {
		match self {
			Self::Pending => "pending",
			Self::Active => "active",
			Self::Done => "done",
		}
	}
}

/// One item of a list body.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Item {
	pub text: String,
	pub state: ItemState,
}

/// What settled a request: the choice picked, by its place among the
/// choices, and any text given with it.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Answer {
	pub choice: Option<u8>,
	pub text: String,
}

/// A prompt waiting on a person. Its control settles it once, and a settled
/// request holds the answer in the control's place.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
	pub prompt: String,
	pub choices: Vec<String>,
	pub free_text: bool,
	pub answer: Option<Answer>,
	pub control: Option<Control>,
}

/// An entry's body. The form says how to draw it, whatever the entry's
/// label, so a reader draws an entry whose label it has never seen.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum Body {
	/// Prose that grows. It renders by the rules a message's text does.
	Text(String),
	/// A change to one file, as the lines of a unified diff.
	Diff {
		path: String,
		patch: String,
	},
	List(Vec<Item>),
	Request(Request),
	/// Another live object, opened from this entry.
	Child(Linked),
	/// Text shown exactly as given.
	Data(String),
	/// A tool use: the exact text it was given, and the exact text it gave
	/// back, which grows as the tool answers.
	Exchange {
		input: String,
		output: String,
	},
}

impl Body {
	/// Whether this body holds a control: a request a reader may answer.
	pub(super) fn holds_control(&self) -> bool {
		matches!(self, Self::Request(request) if request.control.is_some())
	}
	/// The bytes this body counts against its transcript's bound.
	pub fn bytes(&self) -> usize {
		match self {
			Self::Text(text) | Self::Data(text) => text.len(),
			Self::Diff { path, patch } => path.len() + patch.len(),
			Self::Exchange { input, output } => input.len() + output.len(),
			Self::List(items) => items.iter().map(|item| item.text.len()).sum(),
			Self::Request(request) => {
				request.prompt.len()
					+ request.choices.iter().map(String::len).sum::<usize>()
					+ request.answer.as_ref().map_or(0, |answer| answer.text.len())
			}
			Self::Child(_) => 0,
		}
	}
	/// A visible waiting request reserves room for the largest allowed
	/// answer. Settlement exchanges that reserve for the actual answer.
	pub(super) fn budget(&self) -> usize {
		self.bytes()
			+ if matches!(self, Self::Request(request) if request.answer.is_none()) {
				MAX_ANSWER_BYTES
			} else {
				0
			}
	}
	/// The text an append grows, for the forms that grow.
	pub(super) fn growing(&mut self) -> Option<&mut String> {
		match self {
			Self::Text(text)
			| Self::Data(text)
			| Self::Diff { patch: text, .. }
			| Self::Exchange { output: text, .. } => Some(text),
			Self::List(_) | Self::Request(_) | Self::Child(_) => None,
		}
	}
	/// Whether an append can grow this body.
	pub(super) const fn grows(&self) -> bool {
		match self {
			Self::Text(_) | Self::Data(_) | Self::Diff { .. } | Self::Exchange { .. } => true,
			Self::List(_) | Self::Request(_) | Self::Child(_) => false,
		}
	}
	pub(super) fn check(&self) -> Result<(), Refusal> {
		if self.bytes() > MAX_BODY_BYTES {
			return Err(Refusal::Size);
		}
		match self {
			Self::Text(_) | Self::Data(_) | Self::Exchange { .. } | Self::Child(_) => Ok(()),
			Self::Diff { path, .. } => Ok(plain::check(path, MAX_PATH_BYTES)?),
			Self::List(items) => {
				if items.len() > MAX_ITEMS {
					return Err(Refusal::Size);
				}
				let plain = |item: &Item| plain::check(&item.text, MAX_TITLE_BYTES);
				Ok(items.iter().try_for_each(plain)?)
			}
			Self::Request(request) => request.check(),
		}
	}
}

impl Request {
	/// Whether the transcript can hold this request as an entry's body: a
	/// prompt and choices that leave room for the longest answer, at most
	/// [`MAX_CHOICES`] of them, each one plain line.
	pub fn check(&self) -> Result<(), Refusal> {
		if self.choices.len() > MAX_CHOICES {
			return Err(Refusal::Size);
		}
		if self.choices.is_empty() && !self.free_text {
			return Err(Refusal::Form);
		}
		for choice in &self.choices {
			plain::check(choice, MAX_TITLE_BYTES)?;
			if choice.is_empty() {
				return Err(Refusal::Text);
			}
		}
		// What a request asks leaves room for the longest answer, so one that
		// was opened can always be answered.
		let asks = self.prompt.len() + self.choices.iter().map(String::len).sum::<usize>();
		if asks > MAX_BODY_BYTES - MAX_ANSWER_BYTES {
			return Err(Refusal::Size);
		}
		if self.answer.is_some() && self.control.is_some() {
			return Err(Refusal::Settled);
		}
		Ok(())
	}
	/// Whether this request can be the body of an entry at `status`. An
	/// answer and a settled status come together or not at all.
	pub(super) fn stands(&self, status: Status) -> Result<(), Refusal> {
		match &self.answer {
			Some(answer) => self.settles(answer, status),
			None if status.settled() => Err(Refusal::Answer),
			None => Ok(()),
		}
	}
	/// Whether `answer` is one this request offers, so it settles the
	/// request as done.
	pub fn takes(&self, answer: &Answer) -> bool {
		self.settles(answer, Status::Done).is_ok()
	}
	/// Whether `answer` settles this request as `status`. A request is done
	/// when someone chose or wrote something it offers. One nobody answered
	/// is declined, and so is one answered with a refusal. A failed request
	/// carries no answer because its send could not be confirmed.
	pub(super) fn settles(&self, answer: &Answer, status: Status) -> Result<(), Refusal> {
		if answer.text.len() > MAX_ANSWER_BYTES {
			return Err(Refusal::Size);
		}
		let offered = answer
			.choice
			.is_none_or(|choice| usize::from(choice) < self.choices.len())
			&& (answer.text.is_empty() || self.free_text);
		let empty = answer.choice.is_none() && answer.text.is_empty();
		let settled = match status {
			Status::Done => !empty,
			Status::Declined => true,
			Status::Failed => empty,
			Status::Pending | Status::Active => false,
		};
		if offered && settled {
			Ok(())
		} else {
			Err(Refusal::Answer)
		}
	}
}

/// What a copy holds of an entry's body.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Content {
	Body(Body),
	/// The share does not show this body.
	Withheld,
	/// The source dropped this body to stay within its bound.
	Trimmed,
}

impl Content {
	pub fn bytes(&self) -> usize {
		match self {
			Self::Body(body) => body.bytes(),
			Self::Withheld | Self::Trimmed => 0,
		}
	}
	pub(super) fn budget(&self) -> usize {
		match self {
			Self::Body(body) => body.budget(),
			Self::Withheld | Self::Trimmed => 0,
		}
	}
	/// Whether a trim may drop this content: a body, except a link to a
	/// child, which stands as its entry opened.
	pub(super) const fn trims(&self) -> bool {
		matches!(self, Self::Body(body) if !matches!(body, Body::Child(_)))
	}
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Entry {
	pub id: EntryId,
	/// The producer's word for what this entry is.
	pub label: Word,
	pub voice: Voice,
	/// The line a person said, when the entry holds one and the line has a
	/// shared identity. A producer's entry says none.
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub said: Option<LineRef>,
	pub title: String,
	pub status: Status,
	/// Whether the body is part of the outline, so every share shows it.
	pub outlined: bool,
	/// When the entry began and when it settled, in the producer's
	/// milliseconds. The model stores them and reads no clock.
	pub began: u64,
	pub ended: Option<u64>,
	pub content: Content,
}

impl Entry {
	/// Whether the transcript can hold this entry: a plain title, a status
	/// that agrees with when it ended, a body it can hold, and a line only
	/// where a person spoke. A person's entry may name no line, because the
	/// words may come from a prompt sent outside a conversation or from a
	/// direct line whose author numbered none, so only the producer's entry
	/// is refused one.
	pub(super) fn check(&self) -> Result<(), Refusal> {
		if self.said.is_some() && self.voice != Voice::Person {
			return Err(Refusal::Said);
		}
		plain::check(&self.title, MAX_TITLE_BYTES)?;
		if self.began > super::MAX_MOMENT || self.ended.is_some_and(|at| at > super::MAX_MOMENT) {
			return Err(Refusal::Time);
		}
		if self.ended.is_some() != self.status.settled() {
			return Err(Refusal::Order);
		}
		let Content::Body(body) = &self.content else {
			return Ok(());
		};
		body.check()?;
		match body {
			Body::Request(request) => request.stands(self.status),
			_ => Ok(()),
		}
	}
	/// Whether this entry is a request still waiting for its answer. The
	/// source never gives one up to make room.
	pub(super) fn waits(&self) -> bool {
		matches!(&self.content, Content::Body(Body::Request(request)) if request.answer.is_none())
	}
}
