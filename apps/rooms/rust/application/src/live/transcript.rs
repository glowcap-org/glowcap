//! The transcript kind: the record of work in progress.
//!
//! A transcript has a head and an ordered list of entries. The head says what
//! the work is, who produces it, and whether it is working, waiting on a
//! person, or closed. An entry has a label, a title, a status, and a body in
//! a form a reader can draw. This module knows no label's meaning.
//!
//! Outline shows the head and each entry's label, title, status, and timing.
//! It shows a body only when its producer marked the entry as part of the
//! outline, or when the body links an object opened under the transcript:
//! that object shows itself as the share shows it, so the link is no content
//! of this one. Full shows every body to a follower at whole depth. Brief depth
//! is the head, the last entry marked as outline, and the newest entry, as
//! the outline shows them. Those are what a brief draws: what the work last
//! said to every reader and the step it is on. Every share shows the same
//! entries and bodies at brief depth, and a control only when the share names
//! its word.
use crate::live::{
	Control, Follow, Linked,
	plain::{self, MAX_TITLE_BYTES, NotPlain},
};
use alloc::{string::String, vec::Vec};
use serde::{Deserialize, Serialize};

mod change;
mod entry;
mod references;
mod sent;
mod shown;
#[cfg(test)]
mod tests;

pub use change::Change;
pub use entry::{Answer, Body, Content, Entry, EntryId, Item, ItemState, Request, Status, Voice};

/// The word a link names a transcript by.
pub const KIND: &str = "transcript";

/// The most entries a transcript holds. Past it the source forgets an old
/// entry, a settled one first, and the transcript counts what it forgot.
pub const MAX_ENTRIES: usize = 256;
/// The largest millisecond value the browser reads without rounding.
const MAX_MOMENT: u64 = crate::fields::MAX_SAFE_INTEGER;
/// A turn may combine this many asks. Its distinct room askers stay visible
/// in the head even when the entries that began it are evicted.
pub const MAX_ROOM_ASKERS: usize = 8;
/// The most body bytes a transcript holds. Past it the source trims the
/// oldest bodies.
pub const MAX_BYTES: usize = 256 * 1024;
/// The most bytes in one body. It is a fraction of the transcript's bound so
/// one entry cannot push out every other.
pub const MAX_BODY_BYTES: usize = 32 * 1024;
/// The longest name a producer gives itself.
pub const MAX_PRODUCER_BYTES: usize = 64;
/// The longest path a diff names, the length a file path may have on Linux.
pub const MAX_PATH_BYTES: usize = 4096;
/// The most items in a list and choices in a request.
pub const MAX_ITEMS: usize = 64;
pub const MAX_CHOICES: usize = 8;
/// The longest text given with an answer.
pub const MAX_ANSWER_BYTES: usize = 2048;
/// The verb a reader calls the head's `stop` control with. It takes nothing
/// and answers nothing.
pub const STOP: &str = "stop";
/// The verb a reader calls a waiting request's control with to answer it.
/// It takes the [`Answer`] as JSON.
pub const ANSWER: &str = "answer";
/// The verb a reader calls a waiting request's control with to decline it.
/// It takes nothing.
pub const DECLINE: &str = "decline";

/// What a reader's call of a waiting request's control says.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Reply {
	Answer(Answer),
	Decline,
}

impl Reply {
	/// The reply a call with `verb` and `body` makes, or none when the verb is
	/// neither [`ANSWER`] nor [`DECLINE`] or the body is not what it takes.
	pub fn called(verb: &str, body: &[u8]) -> Option<Self> {
		match verb {
			ANSWER => serde_json::from_slice(body).ok().map(Self::Answer),
			DECLINE if body.is_empty() => Some(Self::Decline),
			_ => None,
		}
	}
}
/// Why a transcript refuses a change or a state.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
	/// The transcript is closed and takes no more work.
	Closed,
	/// The producer is idle, so nothing reaches it.
	Idle,
	/// No entry has this identity.
	Unknown,
	/// The identity is not later than every entry before it.
	Identity,
	/// The change would move a status backward or reorder the entries.
	Order,
	/// The entry's body is not in a form this change acts on.
	Form,
	/// The request already has its answer.
	Settled,
	/// A waiting request keeps its body and answer control.
	Waiting,
	/// A reference number has two meanings in this state.
	Reference,
	/// The time cannot be represented by the browser.
	Time,
	/// The answer is not one the request offers, or it does not go with the
	/// status the entry settles at.
	Answer,
	/// A title, name, or choice is not one bounded line of plain text.
	Text,
	/// One value is past its own bound.
	Size,
	/// The transcript has no room and nothing left to give up.
	Full,
	/// An entry that is not a person's names a line a person said.
	Said,
}
impl core::fmt::Display for Refusal {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		f.write_str(match self {
			Self::Closed => "the transcript is closed",
			Self::Idle => "an idle transcript's producer takes nothing more",
			Self::Unknown => "the transcript has no entry with that identity",
			Self::Identity => "an entry's identity must be later than every entry before it",
			Self::Order => "a transcript's entries and their statuses only move forward",
			Self::Form => "the entry's body is not in a form this change acts on",
			Self::Settled => "the request already has its answer",
			Self::Waiting => "a request waiting for an answer must keep its body",
			Self::Reference => "one transcript reference number must keep one kind and purpose",
			Self::Time => "a transcript time must be a whole number of milliseconds a browser can read",
			Self::Answer => "a request is done with an answer it offers, declined, or failed without an answer",
			Self::Text => "a title, name, or choice must be one bounded line of plain text",
			Self::Size => "a value in the transcript is past its bound",
			Self::Full => "the transcript has no room left",
			Self::Said => "only a person's entry names the line they said",
		})
	}
}
impl core::error::Error for Refusal {}
impl From<Refusal> for String {
	fn from(refusal: Refusal) -> Self {
		alloc::format!("{refusal}")
	}
}

impl From<NotPlain> for Refusal {
	fn from(not: NotPlain) -> Self {
		match not {
			NotPlain::Size => Self::Size,
			NotPlain::Text => Self::Text,
		}
	}
}

/// How a closed transcript ended. Lost is the session's word for a producer
/// that went away without saying.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Ending {
	Done,
	Stopped,
	Failed,
	Lost,
}
impl Ending {
	pub const ALL: [Self; 4] = [Self::Done, Self::Stopped, Self::Failed, Self::Lost];
	/// The word a copy's state says for this ending.
	pub const fn word(self) -> &'static str {
		match self {
			Self::Done => "done",
			Self::Stopped => "stopped",
			Self::Failed => "failed",
			Self::Lost => "lost",
		}
	}
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Progress {
	Working,
	/// Waiting on a person.
	Waiting,
	/// The producer finished its own work, and work it started and an
	/// entry links still runs. Nothing more reaches the producer, the stop
	/// ends that work, and the transcript closes once that work ends. It
	/// stays idle or closes.
	Idle,
	Closed(Ending),
}
impl Progress {
	/// One of each shape, the closed one standing for every ending.
	pub const ALL: [Self; 4] = [Self::Working, Self::Waiting, Self::Idle, Self::Closed(Ending::Done)];
	/// The word that names the shape, which a closed progress carries its ending under.
	pub const fn word(self) -> &'static str {
		match self {
			Self::Working => "working",
			Self::Waiting => "waiting",
			Self::Idle => "idle",
			Self::Closed(_) => "closed",
		}
	}
	/// Why a transcript at this progress holds no request's control, or none
	/// while it takes them.
	pub(crate) const fn unheard(self) -> Option<Refusal> {
		match self {
			Self::Working | Self::Waiting => None,
			Self::Idle => Some(Refusal::Idle),
			Self::Closed(_) => Some(Refusal::Closed),
		}
	}
	/// Why a transcript at this progress holds no stop, or none while work
	/// still runs to stop.
	pub(crate) const fn unstoppable(self) -> Option<Refusal> {
		match self {
			Self::Closed(_) => Some(Refusal::Closed),
			_ => None,
		}
	}
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Head {
	pub title: String,
	/// The producer's name for itself.
	pub producer: String,
	pub progress: Progress,
	/// Stops the work.
	pub stop: Option<Control>,
	/// The object the work runs within, which outlives it.
	pub within: Option<Linked>,
	#[serde(default, skip_serializing_if = "Vec::is_empty")]
	pub room_askers: Vec<crate::room::author::Author>,
}

impl Head {
	fn check(&self) -> Result<(), Refusal> {
		plain::check(&self.title, MAX_TITLE_BYTES)?;
		plain::check(&self.producer, MAX_PRODUCER_BYTES)?;
		if self.room_askers.len() > MAX_ROOM_ASKERS {
			return Err(Refusal::Size);
		}
		match self.progress.unstoppable() {
			Some(refusal) if self.stop.is_some() => Err(refusal),
			_ => Ok(()),
		}
	}
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Transcript {
	head: Head,
	entries: Vec<Entry>,
	/// Entries this state no longer holds: forgotten by the source, or
	/// outside what a brief follower holds.
	gone: u32,
	/// The lowest identity the next entry may take.
	next: u32,
}

impl Transcript {
	pub fn new(head: Head) -> Result<Self, Refusal> {
		head.check()?;
		Ok(Self {
			head,
			entries: Vec::new(),
			gone: 0,
			next: 0,
		})
	}
	pub fn head(&self) -> &Head {
		&self.head
	}
	pub fn entries(&self) -> &[Entry] {
		&self.entries
	}
	pub fn entry(&self, id: EntryId) -> Option<&Entry> {
		self.position(id).map(|at| &self.entries[at])
	}
	/// How many entries this state no longer holds.
	pub fn gone(&self) -> u32 {
		self.gone
	}
	/// The bytes the retained bodies already occupy.
	pub fn bytes(&self) -> usize {
		self.entries.iter().map(|entry| entry.content.bytes()).sum()
	}
	fn body_budget(&self) -> usize {
		self.entries.iter().map(|entry| entry.content.budget()).sum()
	}
	pub fn closed(&self) -> bool {
		matches!(self.head.progress, Progress::Closed(_))
	}

	fn position(&self, id: EntryId) -> Option<usize> {
		self.entries.binary_search_by_key(&id, |entry| entry.id).ok()
	}
	/// Where the entries a brief follower holds stand, oldest first: the last
	/// entry marked as outline when it is not the newest, then the newest.
	fn brief(&self) -> [Option<usize>; 2] {
		let newest = self.entries.len().checked_sub(1);
		let outlined = self.entries.iter().rposition(|entry| entry.outlined);
		[outlined.filter(|at| Some(*at) != newest), newest]
	}

	fn check(&self) -> Result<(), Refusal> {
		self.head.check()?;
		if self.entries.len() > MAX_ENTRIES {
			return Err(Refusal::Full);
		}
		let mut floor = 0u32;
		for entry in &self.entries {
			entry.check()?;
			if let Some(refusal) = self.head.progress.unheard()
				&& matches!(&entry.content, Content::Body(body) if body.holds_control())
			{
				return Err(refusal);
			}
			if entry.id.0 < floor {
				return Err(Refusal::Identity);
			}
			floor = entry.id.0.checked_add(1).ok_or(Refusal::Identity)?;
		}
		if floor > self.next {
			return Err(Refusal::Identity);
		}
		if self.body_budget() > MAX_BYTES {
			return Err(Refusal::Full);
		}
		self.check_references()
	}
}

/// Whether `follow` shows `entry`'s body.
fn shows_body(follow: &Follow, entry: &Entry) -> bool {
	entry.outlined || follow.whole() || matches!(entry.content, Content::Body(Body::Child(_)))
}
