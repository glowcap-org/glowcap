//! What the owner is asked to do, in the order it was asked.
use glowcap::{Argument, Ref, Resolver, Session};
use rooms_application::{
	live::{
		Depth, FollowerId,
		hosting::{ObjectId, Reach, Refusal, ShareLifetime},
	},
	word::Word,
};
use tokio::sync::oneshot;

/// The most requests one asker has waiting for the owner: each desk, the
/// lifetime waits together, and every reader together. Past it a request
/// is refused in its own turn. What the owner queues for itself counts
/// against none of them.
pub(super) const MAX_ASKED: usize = 64;

/// How a reader settled a send: it took it, it could not be reached, or
/// its bound passed first.
#[derive(Debug)]
pub(super) enum Taken {
	Yes,
	Unreached,
	Late,
}

/// Who queued a job from a turn.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Asker {
	/// The process at this desk.
	Desk(u64),
	/// A process waiting for a share's lifetime to end.
	Lifetime,
	/// Anyone holding a link or a reference a send carried.
	Reader,
}

/// Whether `asker` may queue one more job behind `queued`.
pub(super) fn room(queued: impl Iterator<Item = Option<Asker>>, asker: Asker) -> Result<(), Refusal> {
	if queued.filter(|queued| *queued == Some(asker)).count() >= MAX_ASKED {
		return Err(Refusal::Full);
	}
	Ok(())
}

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
	/// A reader took a send, could not be reached, or let its bound pass.
	Settled {
		object: ObjectId,
		follower: FollowerId,
		taken: Taken,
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
	/// Who asked for this job, or none when the owner queued it.
	pub(super) fn asker(&self) -> Option<Asker> {
		match self {
			Self::Process { desk, .. } => Some(Asker::Desk(*desk)),
			Self::Lifetime { .. } => Some(Asker::Lifetime),
			Self::Follow { .. } | Self::Call { .. } | Self::Unfollow { answer: Some(_), .. } => Some(Asker::Reader),
			Self::Unfollow { answer: None, .. }
			| Self::Settled { .. }
			| Self::Gone { .. }
			| Self::Expire
			| Self::Review { .. } => None,
		}
	}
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

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn a_full_reader_queue_leaves_room_for_each_desk() {
		let readers = || core::iter::repeat_n(Some(Asker::Reader), MAX_ASKED);
		let owners = || core::iter::repeat_n(None, 4 * MAX_ASKED);
		assert_eq!(room(readers().chain(owners()), Asker::Reader), Err(Refusal::Full));
		assert_eq!(room(readers().chain(owners()), Asker::Desk(0)), Ok(()));
		assert_eq!(room(readers().chain(owners()), Asker::Lifetime), Ok(()));
		let desk = || core::iter::repeat_n(Some(Asker::Desk(0)), MAX_ASKED);
		assert_eq!(room(desk(), Asker::Desk(0)), Err(Refusal::Full));
		assert_eq!(room(desk(), Asker::Desk(1)), Ok(()));
	}
}
