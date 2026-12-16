//! Memberships retired from their rows, each until its leave settles. A pass
//! hands a retired worker here and moves on, so no leave sits on the path of
//! a person's join, opening or retry answer. Each leave retries itself with
//! backoff, and this set wakes the supervisor when one settles, so its report
//! shows the outcome. This set is the one authority on which leaves failed:
//! the report and the person's retry and dismissal all read it here. Each
//! leave has its own id, so a row's later membership never shares it.
use super::{MembershipReport, MembershipTarget, Place, Retired};
use crate::{
	Error,
	session::managed::{Membership, supervision::retirement},
};
use rooms_glowcap::client::Tasks;
use tokio::sync::watch;

type Ending = watch::Receiver<Option<core::result::Result<(), Error>>>;

/// Where one leave is.
enum Phase {
	/// Under way on its own, and not failed since it was taken.
	Leaving,
	/// Its last attempt failed this way, and it tries again with backoff.
	Failed(Error),
	/// The person asked for it again after it failed this way, and that
	/// attempt has not ended. The failure shows until it does.
	Retried(Error),
	/// The place refused it in a way no retry changes
	/// (`retirement::final_leave`), so it is not sent again. The failure
	/// shows until the person dismisses it.
	Refused(Error),
	/// Given up, so it reports nothing: a row's membership of the same place
	/// takes what this leave would end, or the person dismissed its final
	/// failure.
	Withdrawn,
}

/// One retired membership and where its leave is.
struct Departure<P: Tasks> {
	target: MembershipTarget,
	membership: Membership<P>,
	ending: Ending,
	phase: Phase,
}
impl<P: Tasks> Departure<P> {
	fn of(&self, id: &str) -> bool {
		self.target.key().1 == id
	}
	fn failure(&self) -> Option<&Error> {
		match &self.phase {
			Phase::Failed(error) | Phase::Retried(error) | Phase::Refused(error) => Some(error),
			Phase::Leaving | Phase::Withdrawn => None,
		}
	}
}

/// The leaves the session still holds. Each one keeps the worker its row
/// retired, and `fold` keeps a leave only while that worker is active, so
/// every leave here is charged against the retained membership bound that
/// rows' workers share (`MAX_RETAINED` in `supervision::ownership`, proved
/// by `failed_retirements_charge_the_population_until_cleanup_succeeds`).
/// The set and the rows' memberships together never exceed one workspace's
/// rows. At that bound a row's next membership fails as retained membership
/// capacity exhausted, which its row shows, until a leave settles or the
/// person dismisses one the place refused for good.
pub(in crate::session::managed) struct Leaving<P: Tasks> {
	departures: Vec<Departure<P>>,
	/// The id the next leave takes. Ids are never reused in a session.
	next: u64,
}
impl<P: Tasks> Default for Leaving<P> {
	fn default() -> Self {
		Self {
			departures: Vec::new(),
			next: 1,
		}
	}
}
impl<P: Tasks> Leaving<P> {
	/// Retire `membership`, a row's worker at `place`, without waiting for
	/// it. Its leave takes the next id.
	pub(super) fn retire(&mut self, place: Place, membership: Membership<P>, retired: Retired) {
		membership.retire(retired);
		let id = self.next;
		self.next = self.next.wrapping_add(1);
		self.departures.push(Departure {
			target: MembershipTarget::Leave {
				id: id.to_string(),
				place,
				retired,
			},
			ending: membership.ending(),
			membership,
			phase: Phase::Leaving,
		});
	}
	/// Take how each leave has ended since the last pass. A settled leave
	/// goes, and a failed one keeps its failure until its next attempt ends.
	pub(super) fn fold(&mut self) {
		self.departures.retain_mut(|departure| {
			let ended = departure.ending.borrow_and_update().clone();
			match ended {
				Some(Ok(())) => false,
				Some(Err(error)) => {
					if !matches!(departure.phase, Phase::Withdrawn) {
						departure.phase = if retirement::final_leave(&error) {
							Phase::Refused(error)
						} else {
							Phase::Failed(error)
						};
					}
					departure.membership.is_active()
				}
				None => departure.membership.is_active(),
			}
		});
	}
	/// A row asks for a membership at `place`, so each earlier leave of that
	/// place is given up before its worker runs, whichever row it came from.
	/// The new membership replaces what that leave would end, so the leave
	/// neither tries again nor reports a failure for a place the person holds.
	pub(super) fn withdraw(&mut self, place: &Place) {
		for departure in &mut self.departures {
			let MembershipTarget::Leave { place: left, .. } = &departure.target else {
				continue;
			};
			if left == place && !matches!(departure.phase, Phase::Withdrawn) {
				departure.membership.withdraw();
				departure.phase = Phase::Withdrawn;
			}
		}
	}
	/// Whether leave `id` failed in a way a retry can change, so the person
	/// may ask for it again.
	pub(in crate::session::managed) fn failed(&self, id: &str) -> bool {
		self.departures
			.iter()
			.any(|departure| departure.of(id) && matches!(departure.phase, Phase::Failed(_) | Phase::Retried(_)))
	}
	/// Whether the place refused leave `id` for good, so the person may
	/// dismiss its failure. A leave still tried is never dismissed, because
	/// giving it up would keep the seat without saying so.
	pub(in crate::session::managed) fn refused(&self, id: &str) -> bool {
		self.departures
			.iter()
			.any(|departure| departure.of(id) && matches!(departure.phase, Phase::Refused(_)))
	}
	/// The person dismissed leave `id`'s final failure, so it reports
	/// nothing more. A seat it would have ended stays until the room ends it
	/// or the connection it came over ends.
	pub(super) fn dismiss(&mut self, id: &str) {
		for departure in &mut self.departures {
			if departure.of(id) && matches!(departure.phase, Phase::Refused(_)) {
				departure.membership.withdraw();
				departure.phase = Phase::Withdrawn;
			}
		}
	}
	/// The person's retry of leave `id` after it failed. Answers whether it
	/// tries again.
	pub(super) fn retry(&mut self, id: &str) -> bool {
		let mut retried = false;
		for departure in &mut self.departures {
			if let Phase::Failed(error) = &departure.phase
				&& departure.of(id)
				&& departure.membership.retry_retirement()
			{
				departure.phase = Phase::Retried(error.clone());
				retried = true;
			}
		}
		retried
	}
	/// Whether the person's retry of leave `id` is still under way, so that
	/// retry is not answered yet.
	pub(super) fn pending(&self, id: &str) -> bool {
		self.departures.iter().any(|departure| {
			matches!(departure.phase, Phase::Retried(_))
				&& departure.of(id)
				&& departure.membership.retirement_status().is_none()
		})
	}
	pub(super) fn append_status(&self, report: &mut MembershipReport) {
		for departure in &self.departures {
			if let Some(error) = departure.failure() {
				report.failures.push((departure.target.clone(), error.clone()));
			}
		}
	}
	/// Resolves once any leave ends an attempt this set has not taken.
	/// Owns its views, so the supervisor waits on it beside its own state.
	pub(super) fn ended(&self) -> impl Future<Output = ()> + use<P> + 'static
	where
		P: 'static,
	{
		let mut endings = self
			.departures
			.iter()
			.map(|departure| {
				let mut ending = departure.ending.clone();
				Box::pin(async move {
					// A dropped sender ends the attempt too.
					let _ = ending.changed().await;
				})
			})
			.collect::<Vec<_>>();
		async move {
			if endings.is_empty() {
				return std::future::pending().await;
			}
			std::future::poll_fn(|context| {
				if endings
					.iter_mut()
					.any(|ending| ending.as_mut().poll(context).is_ready())
				{
					std::task::Poll::Ready(())
				} else {
					std::task::Poll::Pending
				}
			})
			.await;
		}
	}
	/// Take every leave out to close it as the session closes. The set is
	/// shared with the person's retry, so it is never borrowed across a wait.
	pub(super) fn closing(&mut self) -> Closing<P> {
		Closing(std::mem::take(&mut self.departures))
	}
	/// Keep the leaves a failed close left active.
	pub(super) fn keep(&mut self, closing: Closing<P>) {
		self.departures.extend(
			closing
				.0
				.into_iter()
				.filter(|departure| departure.membership.is_active()),
		);
	}
}
/// The leaves a session close holds while it waits on each one.
pub(super) struct Closing<P: Tasks>(Vec<Departure<P>>);
impl<P: Tasks> Closing<P> {
	pub(super) async fn close(&mut self, result: &mut core::result::Result<(), Error>) {
		for departure in &mut self.0 {
			let closed = departure.membership.close().await;
			crate::cleanup::retain(
				result,
				closed.map_err(|error| error.with_context(format!("closing {:?} membership", departure.target))),
			);
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::session::managed::supervision::{Budget, Permit, spawn};
	use std::rc::Rc;

	struct Platform;
	impl Tasks for Platform {
		type Task = rooms_testing::local_set::AbortOnDrop;
		fn spawn(&self, work: impl core::future::Future<Output = ()> + 'static) -> Self::Task {
			rooms_testing::local_set::AbortOnDrop::spawn(work)
		}
	}

	#[tokio::test]
	async fn failing_leaves_stay_within_the_retained_membership_bound() {
		rooms_testing::local_set::run(async {
			let budget = Rc::new(Budget::default());
			let mut leaving = Leaving::<Platform>::default();
			// Far past the retained bound, so a set without one fails here
			// instead of spinning.
			let unbounded = 4096;
			let mut held = 0;
			while let Ok(permit) = Permit::reserve(&budget) {
				assert!(held < unbounded, "the budget refuses a worker past its bound");
				let index = held;
				held += 1;
				let membership = spawn(
					&Platform,
					&budget,
					index.to_string(),
					None,
					move |mut signals| async move {
						drop(permit);
						signals.ready.send_replace(Some(Ok(())));
						signals.stopping.changed().await.unwrap();
						signals
							.finished
							.send_replace(Some(Err(Error::uncertain("the room did not answer"))));
						signals.stopping.changed().await.unwrap();
						Ok(())
					},
				);
				membership.ready().await.unwrap();
				let place = Place::Room {
					directory: "directory".into(),
					room: index.to_string(),
				};
				leaving.retire(place, membership, Retired::Removed);
			}
			for _ in 0..8 {
				tokio::task::yield_now().await;
			}
			leaving.fold();
			let mut report = MembershipReport::default();
			leaving.append_status(&mut report);
			assert!(held > 0, "the budget admits a worker");
			assert_eq!(report.failures.len(), held, "every failing leave is held");
			assert_eq!(budget.active(), held);
			assert!(
				Permit::reserve(&budget).is_err(),
				"a failing leave keeps its charge, so the set cannot pass the bound"
			);
		})
		.await;
	}
}
