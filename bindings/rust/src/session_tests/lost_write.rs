//! Once a close has taken its last frames, their own write decides whether it
//! failed. A finishing close still owes them, so a failed read ends it too.
use super::end_of_stream::next_turn;
use super::ending_stream::{End, Ending, connect_ending};
use super::support::*;
use crate::{Argument, PendingWork};

const LAST: &str = "lost-write";

/// Two Hosts whose server has a tell in a write the partner does not read.
async fn writing() -> (Host, Host, Ending) {
	let (server, client) = (Host::new_host(), Host::new_host());
	server.publish(LAST, || Box::new(|_, _| Ok("here".into()))).unwrap();
	client.publish("inbox", || Box::new(|_, _| Ok(Argument::Void))).unwrap();
	let ending = connect_ending(&client, &server, LAST).await;
	let inbox = ending.accepted.fetch("inbox").await.unwrap();
	ending.end.set(End::Together);
	ending.dialed.fetch(LAST).await.unwrap();
	tokio::time::sleep(Duration::from_secs(1)).await;
	ending.turn(End::Unread);
	ending.accepted.tell(&inbox, "note", &[]).unwrap();
	tokio::time::sleep(Duration::from_secs(1)).await;
	assert!(ending.stalled.get(), "no write waits");
	(server, client, ending)
}

/// The read fails at each scheduler turn of a cancelling close, which owes the
/// partner nothing.
#[tokio::test(start_paused = true)]
async fn a_failed_read_never_fails_a_cancelling_close() {
	LocalSet::new()
		.run_until(async {
			for whole_host in [false, true] {
				for (end, expected) in [
					(End::Severed, None),
					(End::Cut, Some("the partner is gone")),
					(End::Broken, Some("before its deadline")),
				] {
					for turns in 0..20 {
						let (server, client, ending) = writing().await;
						let mut closing = std::pin::pin!(async {
							if whole_host {
								// The Host's own result repeats the session's.
								let _ = server.close(PendingWork::Cancel).await;
								ending.accepted.closed().await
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
						let closed = tokio::time::timeout(Duration::from_secs(6), closing)
							.await
							.unwrap_or_else(|_| panic!("{at}: the close passed its deadline"));
						let seen = format!("{closed:?}");
						assert!(!seen.contains("connection reset"), "{at}: {seen}");
						match expected {
							None => assert!(closed.is_ok(), "{at}: {seen}"),
							Some(cause) => assert!(closed.unwrap_err().to_string().contains(cause), "{at}: {seen}"),
						}
						let _ = server.close(PendingWork::Cancel).await;
						client.close(PendingWork::Cancel).await.unwrap();
					}
				}
			}
		})
		.await;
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
					// The Host may retain the failure this test already asserted.
					let _ = server.close(PendingWork::Cancel).await;
					client.close(PendingWork::Cancel).await.unwrap();
				}
			}
		})
		.await;
}

/// The Host cancels a finish whose grace runs out, so the timeout is the whole
/// result.
#[tokio::test(start_paused = true)]
async fn a_failed_read_adds_nothing_to_a_finish_that_ran_out_of_grace() {
	LocalSet::new()
		.run_until(async {
			let (server, client, ending) = writing().await;
			// The partner reads nothing, so this fetch keeps the finish waiting.
			let waiting = Rc::clone(&ending.accepted.shared);
			let fetch = tokio::task::spawn_local(async move { Session::view(waiting).fetch("inbox").await });
			next_turn().await;
			let grace = Some(Duration::from_millis(10));
			let mut closing = std::pin::pin!(ending.accepted.close(PendingWork::Finish { grace }));
			tokio::time::timeout(Duration::from_millis(1), &mut closing)
				.await
				.expect_err("the close has a fetch to wait for");
			// The Host reads the real clock, which a paused test does not move.
			std::thread::sleep(Duration::from_millis(20));
			tokio::time::timeout(Duration::from_secs(1), &mut closing)
				.await
				.expect_err("the last frames are unwritten");
			assert!(ending.accepted.shared.close_delivered(), "the grace did not run out");
			ending.turn(End::Severed);
			let failure = closing.await.unwrap_err();
			assert_eq!(failure.code(), sys::ERR_TIMEOUT, "{failure:?}");
			assert_eq!(failure.secondary_errors(), [], "{failure:?}");
			fetch.await.unwrap().unwrap_err();
			// The Host may retain the failure this test already asserted.
			let _ = server.close(PendingWork::Cancel).await;
			client.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}
