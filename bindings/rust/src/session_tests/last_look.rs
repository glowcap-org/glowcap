//! What a session owes its partner is settled by the drain that runs before
//! the transport is reported closed. That drain ends only once the releases
//! its own behaviors left behind have run, because a release can queue output.
use super::end_of_stream::next_turn;
use super::ending_stream::{End, connect_ending};
use super::support::*;
use crate::{Argument, PendingWork};
use std::any::Any;
use std::cell::RefCell;

const LAST: &str = "last-look";

/// What a test keeps alive until a behavior drops it.
type Kept = Rc<RefCell<Vec<Box<dyn Any>>>>;

/// Publish `ask`, which leaves each answer to a resolver in `kept`.
fn publish_ask(host: &Host, kept: &Kept) {
	let (deferrer, keeping) = (host.clone(), Rc::clone(kept));
	host.publish("ask", move || {
		Box::new(move |_, _| {
			let answer = deferrer.defer_turn().map_err(|error| error.to_string())?;
			keeping.borrow_mut().push(Box::new(answer));
			Ok(Argument::Void)
		})
	})
	.unwrap();
}

/// The answer the partner waits for when its stream ends.
#[derive(Clone, Copy, Debug)]
enum Owed {
	/// Forwarded over another session, whose release breaks it.
	Session,
	/// Deferred to a resolver, whose drop breaks it.
	Resolver,
}

#[tokio::test(start_paused = true)]
async fn an_answer_broken_by_the_last_drains_own_releases_is_written() {
	LocalSet::new()
		.run_until(async {
			for owed in [Owed::Session, Owed::Resolver] {
				let (server, client, home) = (Host::new_host(), Host::new_host(), Host::new_host());
				let (kept, unanswered) = (Kept::default(), Kept::default());
				let expected = match owed {
					Owed::Session => {
						publish_ask(&home, &unanswered);
						let other = connect_ending(&server, &home, "unused").await;
						let far = other.dialed.fetch("ask").await.unwrap();
						let proxy = other.dialed.caretaker(&far).unwrap().proxy.clone();
						server
							.publish("door", move || {
								Box::new(move |_, _| Ok(Argument::Reference(proxy.clone())))
							})
							.unwrap();
						kept.borrow_mut().push(Box::new(other));
						"connection closed"
					}
					Owed::Resolver => {
						publish_ask(&server, &kept);
						"deferred reply owner was dropped"
					}
				};
				server.publish(LAST, || Box::new(|_, _| Ok("here".into()))).unwrap();
				let ending = connect_ending(&client, &server, LAST).await;
				let ask = match owed {
					Owed::Session => {
						let door = ending.dialed.fetch("door").await.unwrap();
						let Argument::Reference(ask) = ending.dialed.send(&door, "get", &[]).await.unwrap() else {
							panic!("the door gave no reference");
						};
						ask
					}
					Owed::Resolver => ending.dialed.fetch("ask").await.unwrap(),
				};
				let asking = ending.dialed.send(&ask, "ask", &[]);
				tokio::time::sleep(Duration::from_secs(1)).await;
				assert_eq!(
					kept.borrow().len() + unanswered.borrow().len(),
					if matches!(owed, Owed::Session) { 2 } else { 1 }
				);
				ending.end.set(End::Together);
				ending.dialed.fetch(LAST).await.unwrap();
				tokio::time::sleep(Duration::from_secs(1)).await;
				let dropping = Rc::clone(&kept);
				let dropper = server
					.spawn(move |_, _| {
						drop(dropping.take());
						Ok(Argument::Void)
					})
					.unwrap();
				tokio::time::sleep(Duration::from_secs(1)).await;
				// The reader wakes ahead of the drain this tell schedules, so its own
				// last drain is the one that runs the behavior.
				ending.turn(End::Reading);
				server.tell(&dropper, "drop", &[]).unwrap();
				let served = ending.accepted.serve().await;
				let answer = asking.await.unwrap_err();
				assert!(served.is_ok(), "{owed:?}: {served:?}, the partner heard {answer:?}");
				assert!(answer.to_string().contains(expected), "{owed:?}: {answer:?}");
				assert!(kept.borrow().is_empty());
				assert_eq!(answer.kind(), ErrorKind::Broken, "{owed:?}: {answer:?}");
				for host in [server, client, home] {
					host.close(PendingWork::Cancel).await.unwrap();
				}
			}
		})
		.await;
}

/// Output the application queues beside the close's own last frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Queued {
	Nothing,
	/// A tell, just before the close is asked for.
	Tell,
	/// An answer the close waits for, just after the read fails. No writer
	/// pass was asked for when the reader meets the failure.
	Answer,
}

/// The read fails at each scheduler turn of a close. The close is clean when
/// its own last frame is all that is left, and that frame's write then ends it.
/// Any other output left unwritten makes the read the failure.
async fn read_fails_at_each_turn(unread: bool, output: Queued) {
	LocalSet::new()
		.run_until(async {
			let (mut clean, mut taken, mut held) = (0, 0, 0);
			for turns in 0..40 {
				let (server, client) = (Host::new_host(), Host::new_host());
				server.publish(LAST, || Box::new(|_, _| Ok("here".into()))).unwrap();
				let kept = Kept::default();
				publish_ask(&server, &kept);
				client.publish("inbox", || Box::new(|_, _| Ok(Argument::Void))).unwrap();
				let ending = connect_ending(&client, &server, LAST).await;
				let inbox = ending.accepted.fetch("inbox").await.unwrap();
				let ask = ending.dialed.fetch("ask").await.unwrap();
				let _asking = (output == Queued::Answer).then(|| ending.dialed.send(&ask, "ask", &[]));
				ending.end.set(End::Together);
				ending.dialed.fetch(LAST).await.unwrap();
				tokio::time::sleep(Duration::from_secs(1)).await;
				if unread {
					ending.turn(End::Unread);
				}
				let fail = || ending.turn(if unread { End::Broken } else { End::Severed });
				// The reader is woken ahead of what this turn queues.
				if turns == 0 {
					fail();
				}
				if output == Queued::Tell {
					ending.accepted.tell(&inbox, "note", &[]).unwrap();
				}
				let mut closing = std::pin::pin!(ending.accepted.close(PendingWork::Finish { grace: None }));
				// The first poll asks for the close, which then runs as its own task.
				std::future::poll_fn(|cx| {
					assert!(std::future::Future::poll(closing.as_mut(), cx).is_pending());
					std::task::Poll::Ready(())
				})
				.await;
				for _ in 0..turns {
					next_turn().await;
				}
				if turns != 0 {
					fail();
				}
				if output == Queued::Answer {
					let answer = kept.borrow_mut().pop().expect("the call was not deferred");
					answer
						.downcast::<crate::Resolver>()
						.unwrap()
						.fulfill(&"late".into())
						.unwrap();
				}
				let at = format!("unread={unread} {output:?} turns={turns}");
				let mut closed = tokio::time::timeout(Duration::from_secs(1), &mut closing).await;
				let stalled = ending.stalled.get();
				if closed.is_err() {
					assert!(
						output == Queued::Nothing && stalled,
						"{at}: the close waited for its deadline"
					);
					taken += 1;
					ending.turn(End::Severed);
					closed = Ok(closing.await);
				}
				match closed.unwrap() {
					Ok(()) => {
						assert_eq!(output, Queued::Nothing, "{at}: a clean close lost output");
						clean += 1;
					}
					Err(failure) => {
						assert!(failure.to_string().contains("connection reset"), "{at}: {failure:?}");
						let later: Vec<_> = failure.secondary_errors().iter().map(ToString::to_string).collect();
						let discarded = later.iter().any(|error| error.contains("QueuedOutputDiscarded"));
						assert!(stalled || discarded, "{at}: nothing was unwritten: {failure:?}");
						taken += usize::from(stalled);
						held += usize::from(discarded);
					}
				}
				server.close(PendingWork::Cancel).await.unwrap();
				client.close(PendingWork::Cancel).await.unwrap();
			}
			let counts = format!("unread={unread} {output:?}: clean={clean} taken={taken} held={held}");
			assert_eq!(clean == 40, output == Queued::Nothing, "{counts}");
			assert_eq!(taken != 0, unread && output != Queued::Answer, "{counts}");
			assert_eq!(held != 0, !matches!(output, Queued::Nothing), "{counts}");
		})
		.await;
}

#[tokio::test(start_paused = true)]
async fn a_read_that_fails_at_any_turn_of_a_close_is_never_replaced() {
	read_fails_at_each_turn(false, Queued::Nothing).await;
}

#[tokio::test(start_paused = true)]
async fn a_read_that_fails_at_any_turn_of_a_close_with_input_unread_is_never_replaced() {
	read_fails_at_each_turn(true, Queued::Nothing).await;
}

#[tokio::test(start_paused = true)]
async fn a_read_that_fails_at_any_turn_of_a_close_with_a_tell_queued_is_never_replaced() {
	read_fails_at_each_turn(true, Queued::Tell).await;
}

#[tokio::test(start_paused = true)]
async fn a_read_that_fails_at_any_turn_of_a_close_with_an_answer_owed_is_never_replaced() {
	read_fails_at_each_turn(true, Queued::Answer).await;
}
