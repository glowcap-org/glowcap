//! What the owner is asked to do, in the order it was asked.
use glowcap::{Argument, Ref, Resolver, Session};
use rooms_application::{
	failure::FailureCode,
	live::{
		Depth, FollowerId,
		hosting::{self, ObjectId, Reach, Refusal, ShareLifetime},
	},
	word::Word,
};
use tokio::sync::oneshot;

/// The most requests one asker has waiting for the owner: each desk, each
/// share lifetime, and each connection a reader asks over, with this host's
/// readers as one. Past it a request is refused in its own
/// turn. What the owner queues for itself counts against none of them.
pub(super) const MAX_ASKED: usize = 64;
/// The most requests every reader together has waiting. Every place a
/// session gives a follow, asked again at once, is the largest burst honest
/// readers make.
pub(super) const MAX_READERS_ASKED: usize = hosting::MAX_FOLLOWS;
/// The most requests every desk together has waiting: `MAX_ASKED` at each
/// of the `MAX_PROCESSES` places a session gives, the most its processes
/// ask at once.
pub(super) const MAX_DESKS_ASKED: usize = hosting::MAX_PROCESSES * MAX_ASKED;
/// The most waits every share lifetime together has queued: `MAX_ASKED` on
/// the lifetime of each share of each open object, as many lifetimes as are
/// current at once.
pub(super) const MAX_LIFETIMES_ASKED: usize = hosting::MAX_OPEN * hosting::MAX_SHARES * MAX_ASKED;

/// How a reader settled a send: it took it, it could not be reached, or
/// its bound passed first.
#[derive(Debug)]
pub(super) enum Taken {
	Yes,
	Unreached,
	Late,
}

/// Who queued a job from a turn. `C` is the connection a reader asked
/// over, and `L` the share lifetime a wait names.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Asker<C, L = ShareLifetime> {
	/// The process at this desk.
	Desk(u64),
	/// Whoever waits for this share lifetime to end.
	Lifetime(L),
	/// Anyone holding a link or a reference a send carried, by the
	/// connection it asked over, or none from this host.
	Reader(Option<C>),
}

/// The connection a reader asked over, the same as another only when it
/// is the same connection.
#[derive(Clone, Copy)]
pub(super) struct Connection<'a>(pub(super) &'a Session);
impl PartialEq for Connection<'_> {
	fn eq(&self, other: &Self) -> bool {
		self.0.same_connection(other.0)
	}
}

impl<C, L> Asker<C, L> {
	/// The most jobs every asker of this kind together has queued.
	const fn total(&self) -> usize {
		match self {
			Self::Desk(_) => MAX_DESKS_ASKED,
			Self::Lifetime(_) => MAX_LIFETIMES_ASKED,
			Self::Reader(_) => MAX_READERS_ASKED,
		}
	}
}

/// Whether `asker` may queue one more job behind `queued`: it has fewer
/// than `MAX_ASKED`, and its kind fewer than its total.
pub(super) fn room<C: PartialEq, L: PartialEq>(
	queued: impl Iterator<Item = Option<Asker<C, L>>>,
	asker: &Asker<C, L>,
) -> Result<(), Refusal> {
	let kind = core::mem::discriminant(asker);
	let (mut same, mut kin) = (0, 0);
	for queued in queued.flatten() {
		kin += usize::from(core::mem::discriminant(&queued) == kind);
		same += usize::from(queued == *asker);
	}
	if same >= MAX_ASKED || kin >= asker.total() {
		return Err(Refusal::Full);
	}
	Ok(())
}

/// Both the queue and the object table can run out of room before taking an
/// open. Their refusal proves that no object was made.
pub(super) fn admission_line(refusal: Refusal) -> String {
	match refusal {
		full @ Refusal::Full => FailureCode::AdmissionBusy.line(full),
		other => other.into(),
	}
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
		from: Option<Session>,
		answer: Resolver,
	},
	/// A reader asked to stop, or its connection ended and nobody waits
	/// for an answer.
	Unfollow {
		reach: Reach,
		inbox: Ref,
		from: Option<Session>,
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
	/// The session changed. Every place's access is read, and the answer is
	/// the first that could not be.
	Review {
		answer: oneshot::Sender<Result<(), String>>,
	},
}
impl Job {
	/// Who asked for this job, or none when the owner queued it.
	pub(super) fn asker(&self) -> Option<Asker<Connection<'_>>> {
		match self {
			Self::Process { desk, .. } => Some(Asker::Desk(*desk)),
			Self::Lifetime { lifetime, .. } => Some(Asker::Lifetime(*lifetime)),
			Self::Follow { from, .. }
			| Self::Call { from, .. }
			| Self::Unfollow {
				answer: Some(_), from, ..
			} => Some(Asker::Reader(from.as_ref().map(Connection))),
			Self::Unfollow { answer: None, .. } | Self::Settled { .. } | Self::Gone { .. } | Self::Review { .. } => {
				None
			}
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
			Self::Settled { .. } | Self::Gone { .. } | Self::Review { .. } => None,
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use rooms_application::failure::Failure;

	/// An asker whose connections and lifetimes are numbers.
	type Asked = Asker<u8, u32>;

	/// A reader on connection `on`, or on this host.
	fn reader(on: Option<u8>) -> Option<Asked> {
		Some(Asker::Reader(on))
	}

	/// `MAX_ASKED` jobs from each of `count` askers `of` makes.
	fn full(count: usize, of: impl Fn(u32) -> Asked + Clone) -> impl Iterator<Item = Option<Asked>> + Clone {
		(0..u32::try_from(count).unwrap()).flat_map(move |each| core::iter::repeat_n(Some(of(each)), MAX_ASKED))
	}

	#[test]
	fn a_full_connection_leaves_room_for_each_desk_and_the_owner_takes_none() {
		let full = || core::iter::repeat_n(reader(Some(0)), MAX_ASKED);
		let owners = || core::iter::repeat_n(None, 4 * MAX_ASKED);
		let full = || full().chain(owners());
		assert_eq!(room(full(), &Asker::Reader(Some(0))), Err(Refusal::Full));
		assert_eq!(room(full(), &Asker::Desk(0)), Ok(()));
		let desk = || core::iter::repeat_n(Some(Asked::Desk(0)), MAX_ASKED);
		let refused = room(desk(), &Asker::Desk(0)).unwrap_err();
		assert_eq!(refused, Refusal::Full);
		let line = admission_line(refused);
		let failure = Failure::parse(&line).unwrap();
		assert_eq!(failure.code, FailureCode::AdmissionBusy);
		assert!(failure.refused_before_dispatch());
		assert_eq!(room(desk(), &Asker::Desk(1)), Ok(()));
	}

	#[test]
	fn one_connection_full_leaves_room_for_another() {
		let full = || core::iter::repeat_n(reader(Some(0)), MAX_ASKED);
		assert_eq!(room(full(), &Asker::Reader(Some(1))), Ok(()));
		assert_eq!(room(full(), &Asker::Reader(None)), Ok(()));
		let here = core::iter::repeat_n(reader(None), MAX_ASKED);
		assert_eq!(room(here, &Asker::Reader(None)), Err(Refusal::Full));
	}

	#[test]
	fn every_reader_together_is_refused_past_its_bound() {
		let connections = MAX_READERS_ASKED / MAX_ASKED;
		let on = |connection| core::iter::repeat_n(reader(Some(connection)), MAX_ASKED);
		let crowd = || (0..connections).flat_map(|connection| on(u8::try_from(connection).unwrap()));
		let fresh = Asker::Reader(Some(u8::MAX));
		assert_eq!(room(crowd(), &fresh), Err(Refusal::Full));
		assert_eq!(room(crowd().skip(1), &fresh), Ok(()));
		assert_eq!(room(crowd(), &Asker::Desk(0)), Ok(()));
		assert_eq!(room(crowd(), &Asker::Lifetime(0)), Ok(()));
	}

	#[test]
	fn every_desk_together_is_refused_past_its_bound() {
		let desks = full(hosting::MAX_PROCESSES, |desk| Asker::Desk(desk.into()));
		let another = Asker::Desk(u64::MAX);
		assert_eq!(room(desks.clone(), &another), Err(Refusal::Full));
		assert_eq!(room(desks.skip(1), &another), Ok(()));
	}

	#[test]
	fn every_lifetime_together_is_refused_past_its_bound() {
		let lifetimes = full(MAX_LIFETIMES_ASKED / MAX_ASKED, Asker::Lifetime);
		let another = Asker::Lifetime(u32::MAX);
		assert_eq!(room(lifetimes.clone(), &another), Err(Refusal::Full));
		assert_eq!(room(lifetimes.skip(1), &another), Ok(()));
	}

	#[test]
	fn one_kind_at_its_total_leaves_room_for_the_others() {
		let desks = full(hosting::MAX_PROCESSES, |desk| Asker::Desk(desk.into()));
		assert_eq!(room(desks.clone(), &Asker::Reader(None)), Ok(()));
		assert_eq!(room(desks, &Asker::Lifetime(0)), Ok(()));
		let lifetimes = full(MAX_LIFETIMES_ASKED / MAX_ASKED, Asker::Lifetime);
		assert_eq!(room(lifetimes.clone(), &Asker::Reader(None)), Ok(()));
		assert_eq!(room(lifetimes, &Asker::Desk(0)), Ok(()));
	}
}
