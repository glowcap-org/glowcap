//! How the session says a send, an open, an action, a handback, and an echo
//! settled.
use serde::{Deserialize, Serialize};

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
	/// session does not take it back by itself, and an upload still moving
	/// its files can run past the running bound.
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
