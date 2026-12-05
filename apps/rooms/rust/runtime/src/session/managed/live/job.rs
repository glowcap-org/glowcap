//! What the owner is asked to do, in the order it was asked.
use glowcap::{Argument, Ref, Resolver, Session};
use rooms_application::{
	live::{
		Depth, FollowerId,
		hosting::{ObjectId, Reach, ShareLifetime},
	},
	word::Word,
};
use tokio::sync::oneshot;

/// The most requests waiting for the owner. Past it a request is refused
/// in its own turn.
pub(super) const MAX_ASKED: usize = 64;

/// One thing for the owner to do, in the order it was asked. `from` is the
/// connection a request arrived over, and one from this host has none.
pub(super) enum Job {
	Process {
		desk: u64,
		from: Option<Session>,
		verb: &'static str,
		args: Vec<Argument>,
		answer: Resolver,
	},
	Follow {
		reach: Reach,
		depth: Depth,
		inbox: Ref,
		from: Option<Session>,
		answer: Resolver,
	},
	Call {
		reach: Reach,
		verb: Word,
		body: Vec<u8>,
		answer: Resolver,
	},
	/// A reader asked to stop, or its connection ended and nobody waits
	/// for an answer.
	Unfollow {
		reach: Reach,
		inbox: Ref,
		answer: Option<Resolver>,
	},
	/// A reader took a send, or could not be reached.
	Settled {
		object: ObjectId,
		follower: FollowerId,
		delivered: bool,
	},
	/// The connection of the process at this desk ended.
	Gone {
		desk: u64,
	},
	Lifetime {
		lifetime: ShareLifetime,
		answer: Resolver,
	},
	Expire,
	/// The session changed. Every place's access is read, and the answer is
	/// the first that could not be.
	Review {
		answer: oneshot::Sender<Result<(), String>>,
	},
}
impl Job {
	/// The answer a caller waits on for this job. A review's sweep is
	/// answered where the review is applied.
	pub(super) fn answer(self) -> Option<Resolver> {
		match self {
			Self::Lifetime { answer, .. }
			| Self::Process { answer, .. }
			| Self::Follow { answer, .. }
			| Self::Call { answer, .. } => Some(answer),
			Self::Unfollow { answer, .. } => answer,
			Self::Settled { .. } | Self::Gone { .. } | Self::Expire | Self::Review { .. } => None,
		}
	}
}
