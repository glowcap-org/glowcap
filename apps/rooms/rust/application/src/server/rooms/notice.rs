//! What a room says and asks: the notices members hear, the capabilities
//! given back, the directory events announced, and the history persisted.
use crate::{
	directory::Event,
	room::{
		authority::Kind,
		carries::Carries,
		message::{ChangeKind, LineId},
		policy::RoomPolicy,
	},
	server::{
		Release,
		history::{KeptLine, Persist},
	},
};
use alloc::{borrow::Cow, format, string::String, sync::Arc, vec::Vec};

pub use crate::files::Blob;

/// One thing a member's inbox hears.
#[derive(Clone, Debug, PartialEq)]
pub enum Notice {
	/// Release retained text even when its caller stopped awaiting the answer.
	ReceiptRejected(u64),
	/// A line said, edited, refiled, or withdrawn. The body is the row the
	/// room keeps for the line, shared rather than copied to each member.
	/// The adapter mints one blob capability per file on the hearing
	/// member's own connection.
	Line {
		line: Arc<KeptLine>,
		marker: Option<(ChangeKind, LineId)>,
		files: Vec<Blob>,
	},
	/// One bounded operation string belongs only to the originating subscriber.
	/// The immutable line and file sources remain shared with ordinary delivery.
	CorrelatedLine {
		operation: String,
		line: Arc<KeptLine>,
		marker: Option<(ChangeKind, LineId)>,
		files: Vec<Blob>,
	},
	/// A requested replacement for exactly one subscriber's full post.
	Receipt {
		request: u64,
		line: Arc<KeptLine>,
		id: LineId,
		normalized: bool,
		files: Vec<Blob>,
	},
	/// Who is present, said to the one reader who just arrived.
	Roster(Vec<String>),
	/// How many members watch, told to an arrival and to
	/// everyone when it changes.
	Watching(usize),
	Join {
		nick: String,
		count: usize,
	},
	Leave {
		nick: String,
		count: usize,
	},
	/// Retire a display-only row silently, on eviction or changed spelling.
	Forgotten(String),
	/// One immutable body shared across recipient effects. The adapter copies
	/// names only into each recipient's wire values. Fan-out retains no extra list.
	Offline {
		names: Arc<[String]>,
		count: usize,
	},
	/// Retained offline names sent to one arrival as roster state.
	OfflineRoster(Arc<[String]>),
	ThreadPublicationsChanged,
	AuthorPresenceChanged,
	Profiles(Vec<(String, Arc<crate::room::profile::MemberProfile>)>),
	Profile {
		nick: String,
		profile: Option<Arc<crate::room::profile::MemberProfile>>,
	},
	Away {
		nick: String,
		why: String,
	},
	/// What the room is about: told to an arrival, and announced on change.
	Subject {
		subject: crate::room::subject::Subject,
		changed: bool,
	},
	Listed(bool),
	/// What this room carries, told to an arrival before it is seated.
	Carries(Carries),
	Typing {
		nick: String,
		on: bool,
	},
	/// The room's own line before a departure it caused.
	Said(String),
	Ended(String),
	AuthorityChanged {
		kind: Kind,
		token: String,
	},
	PolicyChanged(RoomPolicy),
}

impl PartialEq for Blob {
	fn eq(&self, other: &Self) -> bool {
		self.description() == other.description()
	}
}

/// A notice for one member's inbox.
#[derive(Clone, Debug, PartialEq)]
pub struct Tell<C, R> {
	pub connection: C,
	pub inbox: R,
	pub notice: Notice,
}

/// A line mutation may change one retained tail. Its distinct result requires
/// the adapter to arrange persistence separately from ordinary room notices.
#[derive(Debug, PartialEq)]
pub struct Mutation<C, R> {
	pub effects: Effects<C, R>,
	pub persist: Option<Persist>,
}
impl<C, R> Default for Mutation<C, R> {
	fn default() -> Self {
		Self {
			effects: Effects::default(),
			persist: None,
		}
	}
}

/// Everything one verb asks the adapter to do, in the order to do it.
#[derive(Debug, PartialEq)]
pub struct Effects<C, R> {
	pub releases: Vec<Release<C, R>>,
	pub tells: Vec<Tell<C, R>>,
	/// Directory events every watcher hears, in order.
	pub events: Vec<Event>,
	/// Connections whose room presence changed: a member seated, moved, or
	/// gone, or a room taken out from under its members. The adapter states
	/// each one's presence for whoever watches the live trace.
	pub presence: Vec<C>,
	/// Whether a row an operator inventory lists may have changed: a room,
	/// its name or listing, or a member's seat, name or away word. False
	/// only for a verb that leaves all of those standing, so whoever lists
	/// them has nothing to read again.
	pub inventory_changed: bool,
}
impl<C, R> Default for Effects<C, R> {
	fn default() -> Self {
		Self {
			releases: Vec::new(),
			tells: Vec::new(),
			events: Vec::new(),
			presence: Vec::new(),
			inventory_changed: true,
		}
	}
}
impl<C, R> Effects<C, R> {
	/// The effects of a verb that only says something: a line, a receipt,
	/// a typing word, a profile, or a thread's publications.
	pub(super) fn said() -> Self {
		Self {
			inventory_changed: false,
			..Self::default()
		}
	}
}
impl<C: Copy, R: Clone> Effects<C, R> {
	pub(super) fn release(&mut self, connection: C, capability: R) {
		self.releases.push(Release { connection, capability });
	}
	pub(super) fn tell(&mut self, connection: C, inbox: R, notice: Notice) {
		self.tells.push(Tell {
			connection,
			inbox,
			notice,
		});
	}
	pub(super) fn extend(&mut self, other: Self) {
		self.releases.extend(other.releases);
		self.tells.extend(other.tells);
		self.events.extend(other.events);
		self.presence.extend(other.presence);
		self.inventory_changed |= other.inventory_changed;
	}
}

impl Notice {
	/// The display text a notice carries beside its tag: borrowed where the
	/// notice already holds the sentence, composed where it does not.
	pub fn said(&self) -> Cow<'_, str> {
		match self {
			Self::Line { line, .. } | Self::CorrelatedLine { line, .. } | Self::Receipt { line, .. } => {
				Cow::Borrowed(&line.text)
			}
			Self::Roster(names) => super::state::roster_said(names).into(),
			Self::Join { nick, count } => format!("{nick} joined ({count} here)").into(),
			Self::Leave { nick, count } => format!("{nick} left ({count} here)").into(),
			Self::Offline { names, count } => {
				if names.len() == 1 {
					format!("{} went offline ({count} here)", names[0]).into()
				} else {
					format!("{} members offline ({count} here)", names.len()).into()
				}
			}
			Self::Away { nick, why } => {
				if why.is_empty() {
					format!("{nick} is back").into()
				} else {
					format!("{nick} is away: {why}").into()
				}
			}
			Self::Subject { subject, changed } => subject.said(*changed).into(),
			Self::Said(text) | Self::Ended(text) => Cow::Borrowed(text),
			Self::ReceiptRejected(_)
			| Self::Profile { .. }
			| Self::Profiles(_)
			| Self::Forgotten(_)
			| Self::Watching(_)
			| Self::OfflineRoster(_)
			| Self::Listed(_)
			| Self::Carries(_)
			| Self::Typing { .. }
			| Self::AuthorityChanged { .. }
			| Self::ThreadPublicationsChanged
			| Self::AuthorPresenceChanged
			| Self::PolicyChanged(_) => Cow::Borrowed(""),
		}
	}
}
