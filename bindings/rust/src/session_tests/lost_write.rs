//! Once a close has taken its last frames, their own write decides whether it
//! failed. A finishing close still owes them, so a failed read ends it too.
use super::end_of_stream::next_turn;
use super::ending_stream::{End, Ending, connect_ending};
use super::support::*;
use crate::{Argument, PendingWork};

const LAST: &str = "lost-write";

/// Two Hosts whose server has nothing to write and holds the client's inbox.
pub(super) async fn idle() -> (Host, Host, Ending, crate::Ref) {
	let (server, client) = (Host::new_host(), Host::new_host());
	server.publish(LAST, || Box::new(|_, _| Ok("here".into()))).unwrap();
	client.publish("inbox", || Box::new(|_, _| Ok(Argument::Void))).unwrap();
	let ending = connect_ending(&client, &server, LAST).await;
	let inbox = ending.accepted.fetch("inbox").await.unwrap();
	ending.end.set(End::Together);
	ending.dialed.fetch(LAST).await.unwrap();
	tokio::time::sleep(Duration::from_secs(1)).await;
	(server, client, ending, inbox)
}

/// Two Hosts whose server has a tell in a write the partner does not read.
pub(super) async fn writing() -> (Host, Host, Ending) {
	let (server, client, ending, inbox) = idle().await;
	ending.turn(End::Unread);
	ending.accepted.tell(&inbox, "note", &[]).unwrap();
	tokio::time::sleep(Duration::from_secs(1)).await;
	assert!(ending.stalled.get(), "no write waits");
	(server, client, ending)
}

/// The read fails at each scheduler turn of a cancelling close, which owes the
/// partner nothing.
async fn read_fails_in_a_cancelling_close(whole_host: bool) {
	LocalSet::new()
		.run_until(async {
			for (end, expected) in [
				(End::Severed, None),
				(End::Cut, Some("the partner is gone")),
				(End::Broken, Some("before its deadline")),
			] {
				for turns in 0..20 {
					let (server, client, ending) = writing().await;
					let mut closing = std::pin::pin!(async {
						if whole_host {
							let host_closed = server.close(PendingWork::Cancel).await;
							let closed = ending.accepted.closed().await;
							assert!(host_closed.is_ok() || host_closed == closed, "{host_closed:?}");
							closed
						} else {
							ending.accepted.close(PendingWork::Cancel).await
						}
					});
					std::future::poll_fn(|cx| {
						assert!(std::future::Future::poll(closing.as_mut(), cx).is_pending());
						std::task::Poll::Ready(())
					})
					.await;
					for _ in 0..turns {
						next_turn().await;
					}
					ending.turn(end);
					let at = format!("whole_host={whole_host} expected={expected:?} turns={turns}");
					let missed = whole_host && expected == Some("before its deadline");
					let closed = tokio::time::timeout(Duration::from_secs(6), closing)
						.await
						.unwrap_or_else(|_| panic!("{at}: the close passed its deadline"));
					let seen = format!("{closed:?}");
					assert!(!seen.contains("connection reset"), "{at}: {seen}");
					match expected {
						None => {
							assert!(closed.is_ok(), "{at}: {seen}");
							// The Host counted its abort as lost with the
							// read, so nothing follows the frame in flight.
							let _ = ending.dialed.closed().await;
							let abort = ending.dialed.shared.partner_abort.borrow();
							assert!(abort.is_none(), "{at}: {abort:?}");
						}
						Some(cause) => assert!(closed.unwrap_err().to_string().contains(cause), "{at}: {seen}"),
					}
					// The Host's own close returns the deadline its session missed.
					assert_eq!(server.close(PendingWork::Cancel).await.is_err(), missed, "{at}");
					client.close(PendingWork::Cancel).await.unwrap();
				}
			}
		})
		.await;
}

#[tokio::test(start_paused = true)]
async fn a_failed_read_never_fails_a_cancelling_close() {
	read_fails_in_a_cancelling_close(false).await;
}

#[tokio::test(start_paused = true)]
async fn a_failed_read_never_fails_a_cancelling_close_of_the_whole_host() {
	read_fails_in_a_cancelling_close(true).await;
}

/// The Host has delivered the close when the partner ends its stream, and the
/// last write then fails.
#[tokio::test(start_paused = true)]
async fn a_last_write_that_fails_after_the_end_of_the_stream_fails_the_close() {
	LocalSet::new()
		.run_until(async {
			for pending in [PendingWork::Cancel, PendingWork::Finish { grace: None }] {
				for ended_first in [false, true] {
					let (server, client, ending) = writing().await;
					let serving = ending.accepted.serve();
					let mut closing = std::pin::pin!(ending.accepted.close(pending));
					tokio::time::timeout(Duration::from_secs(1), &mut closing)
						.await
						.expect_err("the last frames are unwritten");
					assert!(ending.accepted.shared.close_delivered(), "the Host still waits");
					if ended_first {
						ending.turn(End::Stalled);
						tokio::time::timeout(Duration::from_secs(1), &mut closing)
							.await
							.expect_err("the last frames are unwritten");
					}
					ending.turn(End::Gone);
					let at = format!("{pending:?} ended_first={ended_first}");
					let failure = closing.await.expect_err(&at);
					assert!(failure.to_string().contains("the partner is gone"), "{at}: {failure:?}");
					assert_eq!(ending.accepted.closed().await.unwrap_err(), failure, "{at}");
					assert_eq!(serving.await.unwrap_err(), failure, "{at}");
					server.close(PendingWork::Cancel).await.unwrap();
					client.close(PendingWork::Cancel).await.unwrap();
				}
			}
		})
		.await;
}

/// The Host cancels a finish whose grace runs out. The session's own grace is
/// the whole result of its close. The Host's is the result of the Host's close,
/// and the sessions it cancels close clean.
#[tokio::test(start_paused = true)]
async fn a_failed_read_adds_nothing_to_a_finish_that_ran_out_of_grace() {
	LocalSet::new()
		.run_until(async {
			for whole_host in [false, true] {
				let (server, client, ending) = writing().await;
				// The partner reads nothing, so this fetch keeps the finish waiting.
				let waiting = Rc::clone(&ending.accepted.shared);
				let fetch = tokio::task::spawn_local(async move { Session::view(waiting).fetch("inbox").await });
				next_turn().await;
				let grace = Some(Duration::from_millis(10));
				let mut closing = std::pin::pin!(async {
					let finish = PendingWork::Finish { grace };
					if whole_host {
						server.close(finish).await
					} else {
						ending.accepted.close(finish).await
					}
				});
				tokio::time::timeout(Duration::from_millis(1), &mut closing)
					.await
					.expect_err("the close has a fetch to wait for");
				tokio::time::timeout(Duration::from_secs(1), &mut closing)
					.await
					.expect_err("the last frames are unwritten");
				assert!(ending.accepted.shared.close_delivered(), "the grace did not run out");
				assert!(ending.stalled.get(), "no frame is in flight");
				ending.turn(End::Severed);
				let failure = closing.await.unwrap_err();
				assert_eq!(failure.code(), sys::ERR_TIMEOUT, "{failure:?}");
				assert_eq!(failure.secondary_errors(), [], "{failure:?}");
				let closed = ending.accepted.closed().await;
				assert_eq!(closed.err(), (!whole_host).then(|| failure.clone()));
				fetch.await.unwrap().unwrap_err();
				let host_closed = server.close(PendingWork::Cancel).await;
				assert_eq!(host_closed.err(), whole_host.then_some(failure));
				client.close(PendingWork::Cancel).await.unwrap();
			}
		})
		.await;
}

/// The transport took every frame and flushed none when the read fails. The
/// close's own last frame is no loss, and neither is a release ahead of it. A
/// tell ahead of it is one.
#[tokio::test(start_paused = true)]
async fn a_failed_read_counts_every_unflushed_frame_of_a_finishing_close() {
	LocalSet::new()
		.run_until(async {
			for (tell, release) in [(false, false), (false, true), (true, false)] {
				// A dropped `inbox` queues a release, so it lives while none is wanted.
				let (server, client, ending, inbox) = idle().await;
				ending.turn(End::Unread);
				if tell {
					ending.accepted.tell(&inbox, "note", &[]).unwrap();
					tokio::time::sleep(Duration::from_secs(1)).await;
				}
				let _inbox = if release {
					drop(inbox);
					tokio::time::sleep(Duration::from_secs(1)).await;
					None
				} else {
					Some(inbox)
				};
				let mut closing = std::pin::pin!(ending.accepted.close(PendingWork::Finish { grace: None }));
				tokio::time::timeout(Duration::from_secs(1), &mut closing)
					.await
					.expect_err("the last frames are unwritten");
				// The pass whose write waits takes the rest before it flushes.
				ending.turn(End::Buffered);
				tokio::time::timeout(Duration::from_secs(1), &mut closing)
					.await
					.expect_err("the last frames are unflushed");
				assert!(ending.stalled.get(), "tell={tell}: no flush waits");
				let unwritten = ending.accepted.shared.pump().unwrap().unwritten.get();
				assert_eq!(unwritten, 1 + u32::from(tell || release));
				ending.turn(End::Reset);
				let early = tokio::time::timeout(Duration::from_secs(1), &mut closing).await;
				if tell {
					let failure = early.expect("the close waited for its deadline").unwrap_err();
					assert!(failure.to_string().contains("connection reset"), "{failure:?}");
					let later: Vec<_> = failure.secondary_errors().iter().map(ToString::to_string).collect();
					assert_eq!(later.len(), 1, "{failure:?}");
					assert!(later[0].contains("QueuedOutputDiscarded"), "{failure:?}");
				} else {
					early.expect_err("the close did not wait for its last frame");
					ending.turn(End::Severed);
					closing.await.unwrap();
				}
				server.close(PendingWork::Cancel).await.unwrap();
				client.close(PendingWork::Cancel).await.unwrap();
			}
		})
		.await;
}
