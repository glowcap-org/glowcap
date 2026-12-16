//! A reconciliation waits on every target's readiness at once, so a target
//! that waits holds back no sibling's outcome.
use super::{Entry, MembershipReport, MembershipTarget, Memberships, Worker, stands};
use crate::Error;
use rooms_glowcap::client::{Deadline, Tasks};
use std::{future::Future, task::Poll};

/// One target's outcome in this pass. A membership that ended cleanly
/// counts as neither ready nor failed.
enum Readiness {
	Ready,
	Ended,
	Failed(Error),
}

/// What a reconciliation pass tells its caller as it goes.
pub(in crate::session::managed) enum Progress<'a> {
	/// The pass retired or started a worker, and has not yet waited on any.
	Restructured,
	/// This target's own outcome is now known.
	Settled(&'a MembershipTarget),
}

impl<P: Tasks + Deadline + Clone + 'static> Memberships<P> {
	/// Wait on each of `targets` together, telling `settled` about each one as
	/// it settles, then add every outcome to `report` in `targets` order.
	/// Each wake polls every target still waiting, and the registry bounds
	/// how many there are.
	pub(super) async fn settle(
		&self,
		targets: Vec<MembershipTarget>,
		report: &mut MembershipReport,
		mut settled: impl FnMut(&MembershipTarget, &Self),
	) {
		let mut waits = targets
			.iter()
			.map(|target| Some(Box::pin(self.readiness(target))))
			.collect::<Vec<_>>();
		let mut outcomes = targets.iter().map(|_| Readiness::Ended).collect::<Vec<_>>();
		std::future::poll_fn(|context| {
			let mut waiting = false;
			for (index, wait) in waits.iter_mut().enumerate() {
				let Some(future) = wait else { continue };
				match future.as_mut().poll(context) {
					Poll::Ready(outcome) => {
						*wait = None;
						outcomes[index] = outcome;
						settled(&targets[index], self);
					}
					Poll::Pending => waiting = true,
				}
			}
			if waiting { Poll::Pending } else { Poll::Ready(()) }
		})
		.await;
		drop(waits);
		for (target, outcome) in targets.into_iter().zip(outcomes) {
			match outcome {
				Readiness::Ready => report.ready += 1,
				Readiness::Ended => {}
				Readiness::Failed(error) => report.failures.push((target, error)),
			}
		}
	}
	async fn readiness(&self, target: &MembershipTarget) -> Readiness {
		let Some(Entry { worker, .. }) = self.entries.get(target) else {
			return Readiness::Failed(Error::closed("membership left the registry before readiness"));
		};
		let membership = match worker {
			Worker::Refused(failure) => return Readiness::Failed(failure.clone()),
			Worker::Running(membership) => membership,
		};
		if let Some(Err(error)) = membership.status() {
			// A standing refusal waits for an explicit retry or a changed row,
			// and a throttled start keeps the delay its advice named. This
			// wake reattempts any other failure.
			let throttled = error.admission_retry().is_some();
			if !stands(&error) && !throttled {
				membership.retry();
			}
		}
		// A successful retirement is an ordinary lifetime transition. Its
		// existing completion barrier retains actual cleanup failures.
		tokio::select! {
			biased;
			ended = membership.ended() => match ended {
				Ok(()) => Readiness::Ended,
				Err(error) => Readiness::Failed(error),
			},
			ready = membership.ready() => match ready {
				Ok(()) => Readiness::Ready,
				Err(error) => Readiness::Failed(error),
			},
		}
	}
}
