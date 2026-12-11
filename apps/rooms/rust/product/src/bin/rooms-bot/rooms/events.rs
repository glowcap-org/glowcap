//! What a session says to the bot: where an event sits in its stream, which
//! conversation it belongs to, who sent a line, and the line itself with the
//! reference to it a turn it asks names.
use super::{Attachment, Mentions, Scope};
use rooms_application::room::{act::Act, line_ref::LineRef, place::Place};
use serde::{Deserialize, Serialize};
use std::fmt;

/// A position in the session's event stream, as the session wrote it.
#[derive(Clone, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "String", into = "String")]
pub struct Cursor(String);

impl Cursor {
	/// The longest cursor the bot keeps. The bot's state files are bounded by it.
	pub const MAX_BYTES: usize = 128;

	/// A cursor the session wrote. A longer one is refused.
	pub fn new(text: impl Into<String>) -> Option<Self> {
		let text = text.into();
		(text.len() <= Self::MAX_BYTES).then_some(Self(text))
	}

	/// The cursor before every event, which asks for the initial backlog.
	pub fn start() -> Self {
		Self(String::new())
	}

	pub fn as_str(&self) -> &str {
		&self.0
	}
}

impl TryFrom<String> for Cursor {
	type Error = String;
	fn try_from(text: String) -> Result<Self, String> {
		Self::new(text).ok_or_else(|| format!("a cursor is longer than {} bytes", Self::MAX_BYTES))
	}
}

impl From<Cursor> for String {
	fn from(cursor: Cursor) -> Self {
		cursor.0
	}
}

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct ConversationId(String);

impl ConversationId {
	pub fn new(id: impl Into<String>) -> Self {
		Self(id.into())
	}
	pub fn as_str(&self) -> &str {
		&self.0
	}
}
impl fmt::Display for ConversationId {
	fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
		self.0.fmt(f)
	}
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
	Room,
	Direct,
	/// A kind of conversation this bot does not answer in.
	Other,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Sender {
	/// An incoming DM whose original inbox was checked on this posting route.
	DirectPeer(Scope),
	OpeningPeer(Scope, u64),
	/// This session's own member.
	Own,
	/// A settled direct sender event whose originating operation and current
	/// route can be compared to this bot's private post record.
	OwnDirect {
		operation: String,
		scope: Scope,
	},
	/// The room itself, for notices it posts.
	System,
	/// A member a room line names by nickname.
	Member(String),
	/// The other person in a direct conversation. A direct line does not
	/// name its sender.
	Peer,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Change {
	Said,
	/// An edit, a move, or a withdrawal of an earlier line.
	Revised,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Line {
	/// The line's id in its conversation.
	pub id: String,
	/// The reference to the line a turn it asks names. None for a line the
	/// session did not number for both sides, such as one from a direct peer
	/// that sends no numbers.
	pub said: Option<LineRef>,
	pub sender: Sender,
	pub change: Change,
	pub text: String,
	pub files: Vec<Attachment>,
	/// Who a room line addresses. `member` is false on every direct line,
	/// because a direct line always addresses the bot. A room-wide mention
	/// sets `room` and is not a mention of this member.
	pub mentions: Mentions,
	/// Where a room line belongs. A direct conversation is one thread, so its
	/// lines are in the main stream.
	pub place: Place,
	/// What the line does to a live object, when it says.
	pub act: Option<Act>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Body {
	/// Boxed, because a line is far larger than a notice.
	Line(Box<Line>),
	/// Presence, typing, membership, and every other notice.
	Other,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Incoming {
	/// The position just after this event. Reading from it yields only later
	/// events, and it names this event when the event is read again.
	pub cursor: Cursor,
	pub conversation: ConversationId,
	pub kind: Kind,
	pub body: Body,
}

/// The events after a cursor. `cursor` is where to read next. `gap` says the
/// session no longer held some events before it and resumed past them.
/// `unavailable` says some events in this range could not be presented.
/// `unreadable` counts events the read skipped because their rows did not
/// decode, so a damaged row is passed by its cursor rather than read forever.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Batch {
	pub events: Vec<Incoming>,
	pub cursor: Cursor,
	pub gap: bool,
	pub unavailable: bool,
	pub unreadable: usize,
}

/// A private continuation request from the workspace that hosts this bot.
pub struct DirectCall {
	pub handle: super::Handle,
	pub request: rooms_glowcap::client::direct::continuation::ProcessRequest,
	pub reply: glowcap::Resolver,
}

/// Retire one token on its last authorized route and its original host.
pub struct DirectRetirement {
	pub handle: super::Handle,
	pub scope: super::Scope,
	pub turn: [u8; 32],
}

pub enum DirectWork {
	Call(DirectCall),
	Retire(DirectRetirement),
}
