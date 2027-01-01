//! Retirement keeps the actual leave receiver across cancellation and late results.
use super::*;
use glowcap::PendingWork;
use std::{future::poll_fn, rc::Rc, task::Poll};

async fn pending(work: impl Future<Output = Result<()>>) {
	tokio::pin!(work);
	poll_fn(|cx| {
		assert!(work.as_mut().poll(cx).is_pending());
		Poll::Ready(())
	})
	.await;
}

#[tokio::test]
async fn late_seat_and_interrupted_leave_keep_the_exact_receiver() {
	rooms_testing::local_set::run(async {
		let host = Host::from_seed([124; 32]).unwrap();
		let calls = Rc::new(Cell::new(0));
		let answer = Rc::new(RefCell::new(None));
		let seat = host
			.spawn({
				let host = host.clone();
				let calls = calls.clone();
				let answer = answer.clone();
				move |verb, args| {
					assert_eq!(verb, Some("leave"));
					assert!(args.is_empty());
					calls.set(calls.get() + 1);
					*answer.borrow_mut() = Some(host.defer_turn().unwrap());
					Ok(Argument::Void)
				}
			})
			.unwrap();
		let owner = Owner::new(host.clone());
		owner.begin();
		pending(owner.close()).await;
		assert_eq!(calls.get(), 0, "pending admission cannot guess a target");
		owner.ready(seat.clone()).unwrap();
		pending(owner.close()).await;
		assert_eq!(calls.get(), 1);
		pending(owner.close()).await;
		assert_eq!(calls.get(), 1, "interrupted wait cannot send another leave");
		answer.borrow_mut().as_mut().unwrap().fulfill(&Argument::Void).unwrap();
		owner.close().await.unwrap();
		owner.close().await.unwrap();
		assert_eq!(calls.get(), 1);
		drop((answer, owner, seat));
		host.close(PendingWork::Cancel).await.unwrap();
	})
	.await;
}

#[tokio::test]
async fn an_unconfirmed_admission_retires_locally() {
	rooms_testing::local_set::run(async {
		let host = Host::from_seed([125; 32]).unwrap();
		let owner = Owner::new(host.clone());
		owner.begin();
		owner.unconfirmed();
		for _ in 0..2 {
			owner.close().await.unwrap();
		}
		assert!(matches!(*owner.outcome.borrow(), Outcome::Unconfirmed));
		drop(owner);
		host.close(PendingWork::Cancel).await.unwrap();
	})
	.await;
}

#[tokio::test]
async fn a_retired_job_forfeits_only_a_pending_admission_and_wakes_its_close() {
	rooms_testing::local_set::run(async {
		let host = Host::from_seed([126; 32]).unwrap();
		let calls = Rc::new(Cell::new(0));
		let seat = host
			.spawn({
				let calls = calls.clone();
				move |_, _| {
					calls.set(calls.get() + 1);
					Ok(Argument::Void)
				}
			})
			.unwrap();
		// A retired job confirmed no endpoint, so the close waiting on its
		// admission returns at once and sends no leave.
		let owner = Owner::new(host.clone());
		owner.begin();
		let close = owner.close();
		tokio::pin!(close);
		poll_fn(|cx| {
			assert!(
				close.as_mut().poll(cx).is_pending(),
				"a pending admission holds its close"
			);
			owner.forfeit();
			assert!(
				matches!(close.as_mut().poll(cx), Poll::Ready(Ok(()))),
				"the forfeit wakes the close, which finds no endpoint"
			);
			Poll::Ready(())
		})
		.await;
		assert!(matches!(*owner.outcome.borrow(), Outcome::Unconfirmed));
		// An outcome the job already reported stays, and its close leaves.
		let seated = Owner::new(host.clone());
		seated.begin();
		seated.ready(seat.clone()).unwrap();
		seated.forfeit();
		assert!(matches!(*seated.outcome.borrow(), Outcome::Ready(_)));
		seated.close().await.unwrap();
		assert_eq!(calls.get(), 1, "the reported seat is the one left");
		drop((seated, seat));
		host.close(PendingWork::Cancel).await.unwrap();
	})
	.await;
}

/// A seat whose leave the room answers with `refusal`, counting each leave.
fn refusing(host: &Host, refusal: &'static str) -> (Ref, Rc<Cell<usize>>) {
	let calls = Rc::new(Cell::new(0));
	let seat = host
		.spawn({
			let calls = calls.clone();
			move |verb, _| {
				assert_eq!(verb, Some("leave"));
				calls.set(calls.get() + 1);
				Err(refusal.into())
			}
		})
		.unwrap();
	(seat, calls)
}

#[tokio::test]
async fn a_leave_refused_for_good_is_not_sent_again() {
	rooms_testing::local_set::run(async {
		let host = Host::from_seed([127; 32]).unwrap();
		let (seat, calls) = refusing(&host, "invitation-ended: this room invitation has ended");
		let owner = Owner::new(host.clone());
		owner.retire(Retired::Removed);
		owner.begin();
		owner.ready(seat.clone()).unwrap();
		let refused = owner.close().await.unwrap_err();
		assert!(final_refusal(&refused), "{refused}");
		assert!(
			!owner.leaves_alone(),
			"a final refusal waits for the person, not a backoff"
		);
		owner.close().await.unwrap();
		assert_eq!(calls.get(), 1, "no later attempt sends the leave again");
		drop((owner, seat));
		host.close(PendingWork::Cancel).await.unwrap();
	})
	.await;
}

#[tokio::test]
async fn a_refusal_with_no_code_keeps_the_leave_trying() {
	rooms_testing::local_set::run(async {
		let host = Host::from_seed([129; 32]).unwrap();
		let (seat, calls) = refusing(&host, "unknown directory method leave");
		let owner = Owner::new(host.clone());
		owner.retire(Retired::Removed);
		owner.begin();
		owner.ready(seat.clone()).unwrap();
		let refused = owner.close().await.unwrap_err();
		assert!(!final_refusal(&refused), "{refused}");
		assert!(owner.leaves_alone(), "a refusal with no code tries again with backoff");
		owner.close().await.unwrap_err();
		assert_eq!(calls.get(), 2, "each attempt sends the leave");
		drop((owner, seat));
		host.close(PendingWork::Cancel).await.unwrap();
	})
	.await;
}

#[tokio::test]
async fn a_busy_room_keeps_the_leave_trying() {
	rooms_testing::local_set::run(async {
		let host = Host::from_seed([128; 32]).unwrap();
		let busy = "admission-busy: the room is handling as much as it can";
		let (seat, calls) = refusing(&host, busy);
		let owner = Owner::new(host.clone());
		owner.retire(Retired::Removed);
		owner.begin();
		owner.ready(seat.clone()).unwrap();
		let refused = owner.close().await.unwrap_err();
		assert!(!final_refusal(&refused), "{refused}");
		assert!(owner.leaves_alone(), "a passing refusal tries again with backoff");
		owner.close().await.unwrap_err();
		assert_eq!(calls.get(), 2, "each attempt sends the leave");
		drop((owner, seat));
		host.close(PendingWork::Cancel).await.unwrap();
	})
	.await;
}

#[tokio::test]
async fn a_seat_ends_with_the_connection_its_join_went_through() {
	rooms_testing::local_set::run(async {
		let (session, peer) = crate::session::managed::supervision::ownership::tests::lifetime::connection().await;
		let owner = Owner::new(session.host());
		*owner.entered.borrow_mut() = Some(session.borrowed());
		assert!(!owner.seat_connection_ended(), "the join's connection is open");
		session.close(PendingWork::Cancel).await.unwrap();
		assert!(
			owner.seat_connection_ended(),
			"a seat the unconfirmed join may hold ends with its connection, so its leave is done"
		);
		peer.await.unwrap();
	})
	.await;
}
