//! What the table answers: why it refuses, what a reader's reference
//! reaches, and what its session does after a change.
use super::{Handles, ObjectId, ShareId};
use crate::{
	failure::FailureCode,
	live::{
		FollowerId, Held,
		hosted::{Outgoing, Refused},
	},
};
use alloc::{string::String, vec::Vec};

/// Why the table refuses.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Refusal {
	/// The session hosts nothing for the process, or its access was revoked.
	Process,
	/// Another process hosts under the access.
	Attached,
	/// No such object or control, or not one the caller opened or its reach
	/// leads to.
	Object,
	Share,
	Call,
	NoKind,
	/// The process's access is paused.
	Paused,
	/// The process that would answer has gone.
	Gone,
	/// The number already has an object opened under it.
	Occupied,
	Deep,
	Full,
	/// A call or its answer carries too many bytes.
	Size,
	/// A process refused a call with something other than one plain line.
	Line,
	/// The session stopped hosting.
	Closed,
	/// A newer share took the link this one was reached by.
	Replaced,
	/// A process still running holds a share by that name.
	Named,
	/// The process did not settle the call before its bound.
	Unsettled,
	/// A reader did not take a send within its bound.
	Slow,
	Hosted(Refused),
}
impl Refusal {
	/// The code a reader's session turns on. A paused access resumes, and
	/// what is withdrawn stays gone. Every other refusal may not last.
	fn code(&self) -> Option<FailureCode> {
		match self {
			Self::Paused => Some(FailureCode::LiveObjectPaused),
			Self::Share | Self::Object => Some(FailureCode::LiveObjectGone),
			_ => None,
		}
	}
}
impl core::fmt::Display for Refusal {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		let line = match self {
			Self::Process => "this session hosts nothing for that process",
			Self::Attached => "another process already hosts under this access",
			Self::Object => "this session hosts no such live object or control",
			Self::Share => "that share has been withdrawn",
			Self::Call => "the process holds no such call",
			Self::NoKind => "this session hosts no live object of that kind",
			Self::Paused => "the process that hosts this is paused",
			Self::Gone => "the process that answers this control has gone",
			Self::Occupied => "an object is already open under that number",
			Self::Deep => "live objects open no deeper under one another",
			Self::Full => "this session is hosting as much as it can",
			Self::Size => "a control's call or its answer carries too many bytes",
			Self::Line => "a refusal of a control's call is not one plain line",
			Self::Closed => "this session has stopped hosting live objects",
			Self::Replaced => "a newer share took this link",
			Self::Named => "a running process holds a share by that name",
			Self::Unsettled => "the process did not settle this call in time",
			Self::Slow => "a reader did not take a send in time",
			Self::Hosted(refused) => return refused.fmt(f),
		};
		match self.code() {
			Some(code) => f.write_str(&code.line(line)),
			None => f.write_str(line),
		}
	}
}
impl core::error::Error for Refusal {}
impl From<Refusal> for String {
	fn from(refusal: Refusal) -> Self {
		alloc::format!("{refusal}")
	}
}

/// What a session found a process's access to be when it read the grant.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Access {
	Active,
	Paused,
	/// Revoked, or no longer allowing a process to host.
	Ended,
}

/// What a reference a reader holds reaches through a share: an object, or
/// what one of its numbers names. The object's kind says whether a number
/// names a control or another object, which is the one opened under it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Reach {
	pub share: ShareId,
	pub object: ObjectId,
	pub held: Option<Held>,
	pub(super) issuance: Option<u64>,
}

impl Reach {
	pub(super) fn root(share: ShareId, object: ObjectId) -> Self {
		Self {
			share,
			object,
			held: None,
			issuance: None,
		}
	}
}

/// One send for one follower: where it goes, and the references that go
/// beside its last page in the order the send names their numbers.
pub struct Delivery<H: Handles> {
	pub follower: FollowerId,
	pub inbox: H::Inbox,
	pub beside: Vec<H::Reference>,
}

/// What the session does after a change to the table.
pub struct Effects<H: Handles> {
	/// Sends owed to followers. `Hosting::deliver` says where each goes.
	pub sends: Vec<(ObjectId, Outgoing)>,
	/// Where the sends of followers let go went, each with why. Each is
	/// told its copy gets nothing more, in the line that refuses a follow
	/// for the same reason.
	pub dropped: Vec<(H::Inbox, Refusal)>,
	/// The links of shares that ended. Each now names nothing.
	pub withdrawn: Vec<H::Link>,
	/// Observations whose exact share or publication has ended.
	pub ended: Vec<H::Answer>,
	/// Calls no process will settle, each with why.
	pub refused: Vec<(H::Answer, Refusal)>,
}
impl<H: Handles> Default for Effects<H> {
	fn default() -> Self {
		Self {
			sends: Vec::new(),
			dropped: Vec::new(),
			withdrawn: Vec::new(),
			ended: Vec::new(),
			refused: Vec::new(),
		}
	}
}
impl<H: Handles> Effects<H> {
	pub fn is_empty(&self) -> bool {
		self.sends.is_empty()
			&& self.dropped.is_empty()
			&& self.withdrawn.is_empty()
			&& self.ended.is_empty()
			&& self.refused.is_empty()
	}
}
