//! The one seam between the bot and a Rooms session. The engine reads typed
//! events after an opaque cursor, sends lines under operation ids, and saves
//! the files a line carries. How a session is reached, and every wire shape
//! behind it, belongs to the implementations of [`Rooms`]: `captp` for a
//! granted session capability, and `files` for the directory stand-in the
//! process tests drive.
//!
//! The bot relies on these facts about every implementation:
//!
//! - A cursor is opaque. The bot never orders, compares, or parses one. It
//!   orders events by a sequence it assigns itself.
//! - Reading from a cursor yields the events after it in the session's order.
//!   An event's own cursor is stable: reading again from an earlier cursor
//!   yields the same event with the same cursor, so the bot recognizes a
//!   replayed event by that cursor alone.
//! - A send names an operation and a base, the revision the bot read and
//!   recorded before it sent. Sending the same operation at the same base
//!   again posts nothing new and answers from the first send's receipt. The
//!   bot never sends an operation at a second base.
//! - A send at a base the workspace has since moved past is refused as
//!   [`Outcome::Conflict`] and installs nothing. The session never admits an
//!   operation at that base again, so a send still on its way cannot post
//!   once a resend at its base was refused.
//! - Receipts are durable across session restarts. A session keeps a bounded
//!   set of them, and it never lets go of a send still running, of a
//!   committed receipt nobody kept, or of an unresolved one, until its
//!   sender releases it or the access that sent it is revoked. An unresolved
//!   receipt reads unknown, as a paused send's does, and stays that way until
//!   its sender releases it.
//!   Once that access is revoked it gives back every receipt whose send no
//!   longer runs. A send still running stays until it settles or stops.
//!   It may let go of any other, including a settled unknown one whose line
//!   posted. A receipt it no longer holds is
//!   [`Outcome::Absent`], which proves nothing, so the bot asks
//!   [`Rooms::echoed`] whether the line reached activity before it decides
//!   anything.
//! - Every receipt the bot stops caring about is kept or released, because
//!   the receipts it leaves behind would fill the session's places and stop
//!   every command, the owner's included.
//! - A send that has not settled comes back [`Outcome::Pending`] after the
//!   session's own wait (15 seconds for the CapTP view). The bot also gives
//!   each call [`SEND_DEADLINE`] and observes a call still open then.
//! - A committed line is kept with [`Rooms::keep`], so the session holds its
//!   authority and releases its receipt. Keeping a kept line succeeds.
//! - [`Does`] names what a send does, and every call about one send
//!   (`send`, `observe`, `keep`, `release`, `echoed`) names it the same way.
//!   A say's echo in activity names its operation, and a rewrite's is its
//!   line holding its text.
//! - Dropping a future loses nothing. A read that is dropped is asked again
//!   from the same cursor.
//! - A direct-message open sent again under its operation and base is
//!   answered from its first receipt, and its route is kept or given back.
//!   One that never reached the session at that base is introduced then, or
//!   fenced out once the workspace moved past the base.
use rooms_services::session::attached::Introduction;
use serde::{Deserialize, Serialize};
use std::{future::Future, path::Path, time::Duration};

mod errors;
mod events;
mod publication_routes;
mod scope;
mod spot;
pub use errors::{OpenLiveError, RoomsError, RoomsErrorKind, TranscriptHostError};
pub use events::{
	Batch, Body, Change, ConversationId, Cursor, DirectCall, DirectRetirement, DirectWork, Incoming, Kind, Line, Sender,
};
pub use publication_routes::PublicationRoutes;
pub use scope::Scope;
pub use spot::Spot;
pub mod captp;
#[cfg(feature = "test-support")]
pub mod files;

/// How long the bot waits for one send or observe call before it treats the
/// line as unsettled and tries the same operation again.
pub const SEND_DEADLINE: Duration = Duration::from_secs(30);
/// How long the bot waits to save one attachment.
pub const FETCH_DEADLINE: Duration = Duration::from_secs(120);
/// How long the bot waits for one read of events, including the session's
/// own long poll.
pub const READ_DEADLINE: Duration = Duration::from_secs(120);

use rooms_application::live::hosting::{Call, ObjectId, ShareId};
pub use rooms_application::live::transcript::Transcript;
pub use rooms_application::live::{Live, Share, transcript::Change as TranscriptChange};
/// The secret a share is named by, which keeps its link.
pub type ShareName = [u8; rooms_glowcap::live::NAME_BYTES];
pub use rooms_application::room::{
	links::{LineLink, LineLinks},
	mentions::Mentions,
	place::{Place, ThreadWord},
};
pub use rooms_services::session::attached::{Attachment, Holder};

/// The session revision a send is made at. The bot records it before the
/// send and uses it for every later look at the same operation.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Base(pub u64);

/// What an operation does to a conversation's lines. Every call about an
/// operation names it by this, so a send, a look, a keep, and a release are
/// always about the same session command (`captp` maps each to its command).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Does {
	/// Say a new line, which carries `links`, none for an ordinary line, and
	/// belongs at `place`, the main stream for an ordinary line.
	Say {
		#[serde(default, skip_serializing_if = "LineLinks::is_empty")]
		links: LineLinks,
		#[serde(default, skip_serializing_if = "Spot::is_main")]
		place: Spot,
	},
	/// Replace the text of the numbered line, which keeps its links.
	Rewrite { line: u64 },
}

impl Default for Does {
	fn default() -> Self {
		Self::plain()
	}
}

impl Does {
	/// An ordinary line, which carries no links and belongs in the main stream.
	pub fn plain() -> Self {
		Self::Say {
			links: LineLinks::default(),
			place: Spot::default(),
		}
	}

	/// An ordinary line that belongs at `place`.
	pub fn placed(place: Place) -> Self {
		Self::Say {
			links: LineLinks::default(),
			place: Spot(place),
		}
	}

	/// Whether this is an ordinary line, which carries no links and belongs
	/// in the main stream.
	pub fn is_plain(&self) -> bool {
		*self == Self::plain()
	}
}

/// The links a test's agent line carries: one to a transcript.
#[cfg(test)]
pub fn transcript_links() -> LineLinks {
	use rooms_application::room::links::LineLink;
	LineLinks::new([LineLink::new("transcript", "ocapn://abc.tcp-testing-only/s/one").unwrap()]).unwrap()
}

/// One send to the session: a conversation, the operation that names it, the
/// text it carries, and what it does with the text.
#[derive(Clone, Copy, Debug)]
pub struct Outgoing<'a> {
	pub conversation: &'a ConversationId,
	/// Names this send. See the module notes for what repeating it means.
	pub operation: &'a str,
	/// The new line's text, or the text the numbered line is rewritten to.
	pub text: &'a str,
	pub does: &'a Does,
}

#[cfg(feature = "test-support")]
impl<'a> Outgoing<'a> {
	/// An ordinary line saying `text`.
	pub fn say(conversation: &'a ConversationId, operation: &'a str, text: &'a str) -> Self {
		static PLAIN: std::sync::LazyLock<Does> = std::sync::LazyLock::new(Does::plain);
		Self {
			conversation,
			operation,
			text,
			does: &PLAIN,
		}
	}
}

/// How a send or an observation settled.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Outcome {
	/// The session holds the line, which may still need keeping.
	Committed,
	/// The send is still running in the session.
	Pending,
	/// The session's receipt says it cannot tell whether the line posted,
	/// because the work that would settle it ended.
	Unknown,
	/// The session holds no receipt for the operation: it never received the
	/// send, or it let the settled receipt go.
	Absent,
	/// Nothing was committed. A new operation may send the line again.
	Conflict,
}

/// How a direct-message open settled when it was looked at again.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum OpenSettled {
	/// Its route is kept in this conversation.
	Opened(String),
	/// Another open already reached the member, so its route was given back.
	Reused(String),
	/// Nothing was committed.
	Unapplied,
	/// It committed, but its route could not be kept and was given back, so
	/// no conversation reaches the member through it.
	Released,
	/// It is still running in the session, and may still commit.
	Pending,
	/// The session cannot say whether it committed, because the work that
	/// would settle it ended. Looking again never settles it.
	Unknown,
}

/// How the files of a post stand once it committed. A line or command that
/// carries none is [`Standing::Whole`].
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Standing {
	/// The line stands with every file it carries.
	Whole,
	/// The line stands and some of its files did not arrive.
	Partial,
	/// The line stands, and nothing says whether its files arrived.
	Unknown,
}

/// How an agent's action settled when the session was asked about its
/// receipt by its operation alone.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ActionSettled {
	/// The session holds no receipt of it this access can still settle: it was
	/// kept or given back, or it left the session's window of receipts.
	Gone,
	/// It committed, and what it returned is kept. A post's files stand as
	/// said.
	Kept(Standing),
	/// It committed nothing.
	Unapplied,
	/// It committed, but what it returned could not be kept, and the session
	/// took its receipt back.
	Released,
	/// It is still running in the session, and may still commit.
	Pending,
	/// The session cannot say whether it committed, because the work that
	/// would settle it ended. Looking again never settles it.
	Unknown,
}

/// What the session answered when the bot gave a receipt back.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Handback {
	/// The receipt holds no place with the session: it was released now or
	/// before, the session held none, or its result was adopted.
	Taken,
	/// The session is running the receipt's request, so it changed nothing and
	/// the receipt still holds its place. The bot releases again later: the
	/// session does not take it back by itself, and a running upload's fill
	/// is not bounded by the observation deadline.
	Running,
}

/// Whether a line reached activity, read from the activity after a cursor.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Echo {
	/// An event of this conversation names a say's operation, or shows the
	/// line a rewrite names holding the rewrite's text, so the line posted.
	Found,
	/// Activity after the cursor holds no such event, and nothing was lost
	/// from it.
	NotFound,
	/// The session restarted after the cursor, so activity cannot tell
	/// whether the line posted.
	Restarted,
	/// Activity lost events after the cursor, could not show some, or ran
	/// past the read bound, so its absence proves nothing.
	Unknowable,
}

/// Whether a read of activity waits for news.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Wait {
	/// The session may hold the read until an event arrives, and an empty
	/// batch means it timed out.
	Hold,
	/// The session answers at once, and an empty batch means the cursor is
	/// the head of activity.
	Poll,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Opening {
	Pending,
	Held,
	Gone,
}

/// A live object in the hosting of one of the bot's connections. A session
/// ends a hosting with its connection and numbers the next one's objects from
/// the start, so the object's number alone would name another object after a
/// reconnect.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Handle {
	/// Which connection hosts it, as the bot numbers its connections.
	pub connection: u64,
	pub object: ObjectId,
}

/// A live object the session now hosts for the bot: the handle later changes
/// name, and the link a line carries so a reader can follow it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Hosted {
	pub handle: Handle,
	pub link: LineLink,
}

/// A share of a hosted object, with its distinct lifetime and public link.
pub struct Shared {
	pub id: ShareId,
	pub link: LineLink,
}

/// The exact hosted share advertised by a room. An observation belongs
/// to the seat the room held when it was made.
pub struct RoomWatch {
	pub shared: Shared,
	observation: Option<(rooms_application::content::session::custody::Coordinate, glowcap::Ref)>,
}

impl RoomWatch {
	pub fn new(shared: Shared) -> Self {
		Self {
			shared,
			observation: None,
		}
	}
}

/// One call a reader made of a control of a live object this bot hosts.
/// [`Rooms::settle`] answers it once.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Called {
	pub handle: Handle,
	pub call: Call,
}

/// A session as the bot uses it. Methods take `&self` so a long read and a
/// send can be in flight together on one task.
pub trait Rooms {
	fn offer_direct_continuation(
		&self,
		_scope: &Scope,
		_handle: Handle,
		_offer: &rooms_glowcap::client::direct::continuation::Offer,
	) -> impl Future<Output = Result<(), RoomsError>> {
		std::future::ready(Err(RoomsError::new(
			RoomsErrorKind::Refused,
			"direct turn recovery is unavailable",
		)))
	}

	fn queue_direct_retirement(&self, _request: DirectRetirement) -> Result<(), RoomsError> {
		Ok(())
	}

	fn next_direct_work(&self) -> impl Future<Output = DirectWork> {
		std::future::pending()
	}

	fn retire_direct_continuation(&self, _request: DirectRetirement) -> impl Future<Output = Result<(), RoomsError>> {
		std::future::ready(Ok(()))
	}

	fn direct_destination(&self, _call: &DirectCall) -> impl Future<Output = Result<Scope, RoomsError>> {
		std::future::ready(Err(RoomsError::new(
			RoomsErrorKind::Refused,
			"direct turn recovery is unavailable",
		)))
	}

	/// Observe a known room author while their question is pending.
	fn asker_presence(
		&self,
		_conversation: &ConversationId,
		_author: rooms_application::room::author::Author,
	) -> Option<super::runner::AskerWatch> {
		None
	}

	/// Check a first return route against the original grant and event origins.
	fn opening(&self, _scope: &Scope, _events: &[Cursor]) -> impl Future<Output = Result<Opening, RoomsError>> {
		std::future::ready(Ok(Opening::Gone))
	}
	/// Production attachments require an original inbox for every direct request.
	fn requires_direct_scope(&self) -> bool {
		true
	}

	/// The revision at which the original grant can post to this exact room seat
	/// or direct route. A backend without scheduled work has no such route.
	fn scoped_base(&self, _scope: &Scope) -> impl Future<Output = Result<Option<Base>, RoomsError>> {
		std::future::ready(Ok(None))
	}

	/// Set what the exact direct inbox answers when its peer reads a standing watch.
	fn publish_direct_thread(
		&self,
		_handle: Handle,
		_scope: &Scope,
		_link: &LineLink,
		_present: bool,
	) -> impl Future<Output = Result<(), RoomsError>> {
		std::future::ready(Ok(()))
	}

	/// The events after `after`, held for news or answered at once as `wait`
	/// says.
	fn events(&self, after: &Cursor, wait: Wait) -> impl Future<Output = Result<Batch, RoomsError>>;
	/// The session's revision now, the base of a new send.
	fn base(&self) -> impl Future<Output = Result<Base, RoomsError>>;
	/// Post one line under its operation at `base`, without keeping it.
	fn send(&self, line: &Outgoing<'_>, base: Base) -> impl Future<Output = Result<Outcome, RoomsError>>;
	/// Look again at a send of the same line, operation, and base without
	/// sending it again. A receipt the session no longer holds is
	/// [`Outcome::Absent`], and a released one still answers its outcome until
	/// newer receipts push it out.
	fn observe(&self, line: &Outgoing<'_>, base: Base) -> impl Future<Output = Result<Outcome, RoomsError>>;
	/// Take the authority of a committed line, so its receipt no longer holds
	/// a place, and answer the number of the line it kept. A line already
	/// kept succeeds. `None` is a line kept whose number is unknown, because
	/// the session already held it and its receipt can no longer be read, and
	/// it is never a failure. A rewrite names no new line, so it answers
	/// `None`. A receipt the session no longer holds, one it settled without
	/// committing, and one already released are refused as
	/// [`RoomsErrorKind::Refused`].
	fn keep(&self, line: &Outgoing<'_>, base: Base) -> impl Future<Output = Result<Option<u64>, RoomsError>>;
	/// Give up the receipt of a send the bot will not keep, without sending
	/// anything, so it no longer holds a place. The session keeps a released
	/// receipt until newer receipts push it out. A receipt already released or
	/// already gone is [`Handback::Taken`], and one whose executor still runs
	/// is [`Handback::Running`].
	fn release(&self, line: &Outgoing<'_>, base: Base) -> impl Future<Output = Result<Handback, RoomsError>>;
	/// Whose receipt `operation` is, read without sending anything, and
	/// answered to any attached access. Only the session's own answer that
	/// another access sent it is [`Holder::Another`]: every other failure is an
	/// error.
	fn holder(&self, operation: &str) -> impl Future<Output = Result<Holder, RoomsError>>;
	/// The operations of this access's own receipts that still keep a place in
	/// the session: unresolved ones, and committed ones whose result is not
	/// kept yet. A read that names no status and changes nothing.
	fn held(&self) -> impl Future<Output = Result<Vec<String>, RoomsError>>;
	/// Connection ready to host a bot card under its assigned nickname.
	fn operator_connection(&self) -> Option<u64> {
		None
	}
	fn operator_nick(&self) -> Option<String> {
		None
	}
	/// This member's nickname in `conversation`, which names the lines it
	/// posts there, or none when the session holds none.
	fn own_nick(&self, conversation: &ConversationId) -> impl Future<Output = Result<Option<String>, RoomsError>>;
	/// One room of the session where this member names no kind, with the
	/// revision it was read at, or none when every room names one. A backend
	/// with no rooms of its own has none.
	fn undeclared_room(&self) -> impl Future<Output = Result<Option<(ConversationId, Base)>, RoomsError>> {
		std::future::ready(Ok(None))
	}
	/// Wake the profile scan when activity reaches a room that has no kind yet.
	fn room_needs_kind(&self) -> impl Future<Output = ()> {
		std::future::pending()
	}
	/// Say, under `operation` at `base`, that this member is a bot in `room`,
	/// which names no kind. A session that moved on from `base` says nothing,
	/// and the next read finds the room again.
	fn declare_bot(
		&self,
		_operation: &str,
		_room: &ConversationId,
		_base: Base,
	) -> impl Future<Output = Result<(), RoomsError>> {
		std::future::ready(Ok(()))
	}
	/// Whether activity after `after` shows the line posted. Activity names a
	/// say by its operation and an edit by its line, so a rewrite's echo is
	/// the event that shows its line holding its text.
	fn echoed(&self, line: &Outgoing<'_>, after: &Cursor) -> impl Future<Output = Result<Echo, RoomsError>>;
	/// Save `attachment` as the new file `destination`, whose parent exists.
	/// An existing destination is refused as [`RoomsErrorKind::Exists`], and a
	/// failed save leaves nothing at the destination. Returns the bytes saved.
	/// Once `stop` ends, the save fails at its next wait on the session, after
	/// the file step under way and its cleanup. Never drop this future while a
	/// save may be under way: that is the one way to leave part of a file.
	fn fetch(
		&self,
		attachment: &Attachment,
		destination: &Path,
		stop: impl Future<Output = ()>,
	) -> impl Future<Output = Result<u64, RoomsError>>;
	/// Send the direct-message open `introduction` again under its
	/// `operation` and `base`, and keep or give back the route it holds.
	fn settle_open(
		&self,
		operation: &str,
		base: Base,
		introduction: &Introduction,
	) -> impl Future<Output = Result<OpenSettled, RoomsError>>;
	/// Give back the session's receipt of the open `introduction` under
	/// `operation` and `base`, which the bot gives up on.
	fn release_open(
		&self,
		operation: &str,
		base: Base,
		introduction: &Introduction,
	) -> impl Future<Output = Result<Handback, RoomsError>>;
	/// Ask the session about the agent's action under `operation`, by its
	/// operation alone, and keep what it committed. This sends and resends
	/// nothing: the session tells this access what it sent.
	fn settle_action(&self, operation: &str) -> impl Future<Output = Result<ActionSettled, RoomsError>>;
	/// Give back the receipt of the agent's action under `operation`, which
	/// the bot gives up on, as `release` gives a line's back.
	fn release_action(&self, operation: &str) -> impl Future<Output = Result<Handback, RoomsError>>;
	/// Host `state` as a live object of its kind and share it as `share`. A
	/// share that fails after the open withdraws the object, so a failure
	/// leaves nothing hosted. The object lasts as the connection does, and a
	/// later call that names it after that connection ended is refused unsent.
	fn host<K: Live>(&self, state: &K, share: &Share) -> impl Future<Output = Result<Hosted, RoomsError>>;
	/// Host the turn's transcript within its preparation budget. A remote
	/// admission may still need cleanup after the caller gives up its wait.
	fn host_transcript(
		&self,
		state: &Transcript,
		share: &Share,
		until: tokio::time::Instant,
	) -> impl Future<Output = Result<Hosted, TranscriptHostError>> {
		async move {
			tokio::time::timeout_at(until, self.host(state, share))
				.await
				.unwrap_or_else(|_| Err(RoomsError::transcript_host_timed_out()))
				.map_err(|error| TranscriptHostError::Open(OpenLiveError::Failed(error)))
		}
	}
	/// Open `state` as a live object of its kind with no share of its own,
	/// alone or at a number of the object hosted as a parent. Each share of
	/// the parent leads to it by that number, as that share shows it, and it
	/// lasts while the parent is hosted. One opened alone lasts as the
	/// connection does, and a share reaches it only through a link.
	fn open<K: Live>(
		&self,
		state: &K,
		under: Option<(Handle, rooms_application::live::Held)>,
	) -> impl Future<Output = Result<Handle, RoomsError>>;
	/// Open within one deadline, including attachment setup. The transport
	/// reports the exact attachment if a dispatched open goes unconfirmed.
	/// The default is for a stand-in whose open commits on the poll that
	/// returns its result.
	fn open_standing_thread(
		&self,
		state: &rooms_application::agents::thread::Thread,
		limit: Duration,
	) -> impl Future<Output = Result<Handle, OpenLiveError>> {
		async move {
			match tokio::time::timeout(limit, self.open(state, None)).await {
				Ok(opened) => opened.map_err(OpenLiveError::Failed),
				Err(_) => Err(OpenLiveError::Failed(RoomsError::standing_open_timed_out())),
			}
		}
	}
	/// Open the operator root on the attachment already hosting its transcript.
	/// A dispatched open can outlive the answer deadline.
	fn open_operator(
		&self,
		state: &rooms_application::agents::bot::Bot,
		connection: u64,
		limit: Duration,
	) -> impl Future<Output = Result<Handle, OpenLiveError>> {
		async move {
			// The file stand-in has only its initial attachment.
			if connection != 0 {
				return Err(OpenLiveError::Failed(RoomsError::gone_live_object(
					"the attachment hosting the transcript ended",
				)));
			}
			match tokio::time::timeout(limit, self.open(state, None)).await {
				Ok(opened) => opened.map_err(OpenLiveError::Failed),
				Err(_) => Err(OpenLiveError::Failed(RoomsError::operator_open_timed_out())),
			}
		}
	}
	/// Name the object hosted as `target` by the number `number` of the one
	/// hosted as `parent`, both on one connection, so each share of the
	/// parent leads to it as an object opened under it would. Each lasts as
	/// it would unlinked, and the link ends with either.
	fn link(
		&self,
		parent: Handle,
		number: rooms_application::live::Held,
		target: Handle,
	) -> impl Future<Output = Result<(), RoomsError>>;
	/// Share the object of kind `K` hosted as `handle` as `share`, and give
	/// the link that names it. The object's other shares stand. A share
	/// `named` by a secret keeps one link: a later share by the same secret,
	/// from this connection or a later one, takes the link over and ends the
	/// earlier share.
	fn share<K: Live>(
		&self,
		handle: Handle,
		share: &Share,
		named: Option<&ShareName>,
	) -> impl Future<Output = Result<Shared, RoomsError>>;
	/// Rooms whose exact installed seat changed since the previous read.
	fn publication_seats_changed(&self) -> impl Future<Output = Vec<ConversationId>> {
		std::future::pending()
	}
	/// The last workspace inspection started before a view was admitted.
	fn publication_probe(&self) -> u64 {
		0
	}
	/// The latest completed inspection used to retire departed views.
	fn publication_routes(&self) -> impl Future<Output = PublicationRoutes> {
		std::future::pending()
	}
	/// Advertise a standing watch through this conversation's current seat.
	fn publish_thread(
		&self,
		_host: Handle,
		_conversation: &ConversationId,
		_key: &rooms_application::room::threads::PublicationKey,
		_watch: &mut RoomWatch,
	) -> impl Future<Output = Result<(), RoomsError>> {
		std::future::ready(Ok(()))
	}
	/// Withdraw the object hosted as `handle`, so nothing links it and
	/// nothing follows it.
	fn withdraw(&self, handle: Handle) -> impl Future<Output = Result<(), RoomsError>>;
	/// Apply `change` to the object of kind `K` hosted as `handle`.
	fn change<K: Live>(&self, handle: Handle, change: &K::Change) -> impl Future<Output = Result<(), RoomsError>>;
	/// The next call of a control of an object this bot hosts, however long
	/// that takes. Dropping the wait loses no call.
	fn called(&self) -> impl Future<Output = Called>;
	/// Answer `called` once, with nothing for a call that was taken or with
	/// the one line that refuses it.
	fn settle(&self, called: &Called, outcome: Result<(), &str>) -> impl Future<Output = Result<(), RoomsError>>;
}
