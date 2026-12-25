//! Input behind a session's outbound limit is held in the Host. The writer
//! makes room by taking a frame, and the held input runs without waiting for
//! the partner to read that frame.
use super::ending_stream::{End, connect_ending};
use super::support::*;

/// The text of the last frame the partner sends.
const LAST: &str = "held-last";

/// The bytes of a reply that alone takes a limited session past its limit.
const REPLY: usize = 2048;

fn limited_host() -> Host {
	let host = Host::new_host();
	host.set_session_limits(crate::SessionLimitOptions {
		outbound_high_water_bytes: REPLY / 2,
		..Default::default()
	})
	.unwrap();
	host
}

/// The reply to call number `run`.
fn numbered(run: usize) -> String {
	format!("{run:0REPLY$}")
}

/// Publish `count` on `server`, and count its runs.
fn publish_count(server: &Host) -> Rc<Cell<usize>> {
	let runs = Rc::new(Cell::new(0));
	let counted = Rc::clone(&runs);
	server
		.publish("count", move || {
			Box::new(move |_, _| {
				counted.set(counted.get() + 1);
				Ok(numbered(counted.get()).into())
			})
		})
		.unwrap();
	runs
}

#[tokio::test(start_paused = true)]
async fn a_held_call_runs_before_the_partner_reads_and_its_reply_arrives() {
	LocalSet::new()
		.run_until(async {
			let (server, client) = (limited_host(), Host::new_host());
			let runs = publish_count(&server);
			let ending = connect_ending(&client, &server, LAST).await;
			let count = ending.dialed.fetch("count").await.unwrap();
			ending.end.set(End::Unread);
			// One read carries every call, and each reply reaches the limit.
			let first = ending.dialed.send(&count, "first", &[]);
			let second = ending.dialed.send(&count, "second", &[]);
			let last = ending.dialed.send(&count, LAST, &[]);
			tokio::time::sleep(Duration::from_secs(1)).await;
			assert_eq!(runs.get(), 2, "the first reply's take makes room for one call");
			ending.turn(End::Together);
			let replies = async { tokio::join!(first, second, last) };
			let (first, second, last) = tokio::time::timeout(Duration::from_secs(1), replies)
				.await
				.expect("a held call never ran");
			assert_eq!(first.unwrap(), numbered(1).into());
			assert_eq!(second.unwrap(), numbered(2).into());
			assert_eq!(last.unwrap(), numbered(3).into());
			assert_eq!(runs.get(), 3);
			server.close(crate::PendingWork::Cancel).await.unwrap();
			client.close(crate::PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// The stream ends while the writer waits on the first reply. That one pass
/// goes on to take the second, whose room lets the last call run.
#[tokio::test(start_paused = true)]
async fn a_held_call_answers_a_slow_partner_that_ended_its_stream() {
	LocalSet::new()
		.run_until(async {
			let (server, client) = (limited_host(), Host::new_host());
			let runs = publish_count(&server);
			let ending = connect_ending(&client, &server, LAST).await;
			let count = ending.dialed.fetch("count").await.unwrap();
			ending.end.set(End::Unread);
			let first = ending.dialed.send(&count, "first", &[]);
			let second = ending.dialed.send(&count, "second", &[]);
			let last = ending.dialed.send(&count, LAST, &[]);
			tokio::time::sleep(Duration::from_secs(1)).await;
			ending.turn(End::Stalled);
			tokio::time::sleep(Duration::from_secs(1)).await;
			assert_eq!(runs.get(), 2, "the partner has read no reply");
			ending.turn(End::Reading);
			ending.accepted.serve().await.unwrap();
			assert_eq!(first.await.unwrap(), numbered(1).into());
			assert_eq!(second.await.unwrap(), numbered(2).into());
			assert_eq!(last.await.unwrap(), numbered(3).into());
			server.close(crate::PendingWork::Cancel).await.unwrap();
			client.close(crate::PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// The Host refuses the last call's bytes for want of room, so the reader still
/// has them when the partner ends its stream. They are fed before that end is
/// reported, and the call is answered.
#[tokio::test(start_paused = true)]
async fn bytes_the_host_refused_are_fed_before_the_end_of_the_stream() {
	LocalSet::new()
		.run_until(async {
			let (server, client) = (limited_host(), Host::new_host());
			let runs = publish_count(&server);
			let ending = connect_ending(&client, &server, LAST).await;
			let count = ending.dialed.fetch("count").await.unwrap();
			ending.end.set(End::Unread);
			let mut calls = Vec::new();
			// Each call is a read of its own. One reply is in the write, and the
			// next fills the queue behind it.
			for verb in [LAST, "queued", "held"] {
				calls.push(ending.dialed.send(&count, verb, &[]));
				tokio::time::sleep(Duration::from_secs(1)).await;
			}
			assert_eq!(runs.get(), 2, "the Host had room for the last call");
			ending.turn(End::Stalled);
			tokio::time::sleep(Duration::from_secs(1)).await;
			ending.turn(End::Reading);
			ending.accepted.serve().await.unwrap();
			for (call, run) in calls.into_iter().zip(1..) {
				assert_eq!(call.await.unwrap(), numbered(run).into());
			}
			server.close(crate::PendingWork::Cancel).await.unwrap();
			client.close(crate::PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// The write fails while the stream is still open and the last call is held.
#[tokio::test(start_paused = true)]
async fn a_failed_write_reports_the_held_call_it_discards() {
	LocalSet::new()
		.run_until(async {
			let (server, client) = (limited_host(), Host::new_host());
			let runs = publish_count(&server);
			let ending = connect_ending(&client, &server, LAST).await;
			let count = ending.dialed.fetch("count").await.unwrap();
			ending.end.set(End::Unread);
			let calls = ["first", "second", LAST].map(|verb| ending.dialed.send(&count, verb, &[]));
			tokio::time::sleep(Duration::from_secs(1)).await;
			assert_eq!(runs.get(), 2, "the last call is held");
			ending.turn(End::Unwritable);
			let failure = ending.accepted.serve().await.unwrap_err();
			assert_eq!(failure.kind(), ErrorKind::Io, "{failure}");
			let later: Vec<_> = failure.secondary_errors().iter().map(ToString::to_string).collect();
			assert_eq!(later.len(), 1, "{failure:?}");
			assert!(later[0].contains("ReceivedInputDiscarded"), "{failure:?}");
			assert_eq!(ending.accepted.closed().await.unwrap_err(), failure);
			for call in calls {
				call.await.unwrap_err();
			}
			// The Host retains the session's failure as its own close result.
			let _ = server.close(crate::PendingWork::Cancel).await;
			client.close(crate::PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// The reader waits for room behind a write in flight when that write fails,
/// or misses the deadline of a close. `serve` and `close` give one failure.
#[tokio::test(start_paused = true)]
async fn a_write_that_ends_a_waiting_reader_gives_serve_and_close_one_failure() {
	LocalSet::new()
		.run_until(async {
			for (end, cause) in [
				(End::Unwritable, "the partner is gone"),
				(End::Unread, "before its deadline"),
			] {
				let (server, client) = (limited_host(), Host::new_host());
				let runs = publish_count(&server);
				let ending = connect_ending(&client, &server, LAST).await;
				let count = ending.dialed.fetch("count").await.unwrap();
				ending.end.set(End::Unread);
				let mut calls = Vec::new();
				// One reply is in the write, the next fills the queue behind it,
				// and the last call is held.
				for verb in [LAST, "queued", "held"] {
					calls.push(ending.dialed.send(&count, verb, &[]));
					tokio::time::sleep(Duration::from_secs(1)).await;
				}
				assert_eq!(runs.get(), 2, "the last call is held");
				let serving = ending.accepted.serve();
				ending.turn(end);
				let failure = if end == End::Unread {
					ending.accepted.close(crate::PendingWork::Cancel).await
				} else {
					ending.accepted.closed().await
				}
				.unwrap_err();
				assert!(failure.to_string().contains(cause), "{cause}: {failure:?}");
				assert_eq!(serving.await.unwrap_err(), failure, "{cause}");
				assert_eq!(ending.accepted.closed().await.unwrap_err(), failure, "{cause}");
				for call in calls {
					call.await.unwrap_err();
				}
				// The Host may retain the failure this test already asserted.
				let _ = server.close(crate::PendingWork::Cancel).await;
				client.close(crate::PendingWork::Cancel).await.unwrap();
			}
		})
		.await;
}

/// A finishing close waits for fetches held behind a reply the partner has not
/// read. Whatever ends the session first settles the close with its failure.
#[tokio::test(start_paused = true)]
async fn a_finishing_close_returns_the_failure_that_ends_its_session() {
	LocalSet::new()
		.run_until(async {
			for (end, cause) in [
				(End::Unwritable, "the partner is gone"),
				(End::Broken, "connection reset"),
				(End::Stalled, "the partner ended its stream"),
			] {
				let (server, client) = (Host::new_host(), Host::new_host());
				server
					.set_session_limits(crate::SessionLimitOptions {
						outbound_high_water_bytes: 1,
						..Default::default()
					})
					.unwrap();
				let ending = connect_ending(&client, &server, LAST).await;
				ending.end.set(End::Unread);
				let fetches = ["first", "second", LAST].map(|name| {
					let dialed = Rc::clone(&ending.dialed);
					tokio::task::spawn_local(async move { dialed.fetch(name).await })
				});
				tokio::time::sleep(Duration::from_secs(1)).await;
				let mut closing = std::pin::pin!(ending.accepted.close(crate::PendingWork::Finish { grace: None }));
				tokio::time::timeout(Duration::from_secs(1), &mut closing)
					.await
					.expect_err("the close has fetches to wait for");
				assert!(!ending.accepted.shared.close_delivered(), "the close did not wait");
				ending.turn(end);
				let failure = tokio::time::timeout(Duration::from_secs(20), &mut closing)
					.await
					.unwrap_or_else(|_| panic!("the close never returned after {cause:?}"))
					.unwrap_err();
				assert!(failure.to_string().contains(cause), "{cause}: {failure:?}");
				assert_eq!(ending.accepted.closed().await.unwrap_err(), failure);
				for fetch in fetches {
					fetch.await.unwrap().unwrap_err();
				}
				// The Host may retain the failure this test already asserted.
				let _ = server.close(crate::PendingWork::Cancel).await;
				client.close(crate::PendingWork::Cancel).await.unwrap();
			}
		})
		.await;
}

/// The Host delivers this close at once, and its last frames wait for the
/// partner to read. A read that fails then ends the session.
#[tokio::test(start_paused = true)]
async fn a_read_that_fails_before_the_last_frames_are_written_fails_the_close() {
	LocalSet::new()
		.run_until(async {
			let (server, client) = (limited_host(), Host::new_host());
			let runs = publish_count(&server);
			let ending = connect_ending(&client, &server, LAST).await;
			let count = ending.dialed.fetch("count").await.unwrap();
			ending.end.set(End::Unread);
			let calls = ["first", "second", LAST].map(|verb| ending.dialed.send(&count, verb, &[]));
			tokio::time::sleep(Duration::from_secs(1)).await;
			assert_eq!(runs.get(), 2, "the last call is held");
			let mut closing = std::pin::pin!(ending.accepted.close(crate::PendingWork::Finish { grace: None }));
			tokio::time::timeout(Duration::from_secs(1), &mut closing)
				.await
				.expect_err("the last frames are unwritten");
			assert!(ending.accepted.shared.close_delivered(), "the Host still waits");
			ending.turn(End::Broken);
			let failure = tokio::time::timeout(Duration::from_secs(1), &mut closing)
				.await
				.expect("the close waited for its deadline")
				.unwrap_err();
			assert!(failure.to_string().contains("connection reset"), "{failure:?}");
			let later: Vec<_> = failure.secondary_errors().iter().map(ToString::to_string).collect();
			assert_eq!(later.len(), 1, "{failure:?}");
			assert!(later[0].contains("QueuedOutputDiscarded"), "{failure:?}");
			assert_eq!(ending.accepted.closed().await.unwrap_err(), failure);
			assert_eq!(ending.accepted.serve().await.unwrap_err(), failure);
			for call in calls {
				call.await.unwrap_err();
			}
			// The Host may retain the failure this test already asserted.
			let _ = server.close(crate::PendingWork::Cancel).await;
			client.close(crate::PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// The lost connection breaks the one call this close waits for. No output was
/// left to write, so the close is clean.
#[tokio::test(start_paused = true)]
async fn a_read_that_fails_under_a_finishing_close_settles_it() {
	LocalSet::new()
		.run_until(async {
			let (server, client) = (Host::new_host(), Host::new_host());
			server.publish(LAST, || Box::new(|_, _| Ok("here".into()))).unwrap();
			let (asked, mut answers) = tokio::sync::mpsc::channel(1);
			let deferrer = client.clone();
			client
				.publish("ask", move || {
					let (deferrer, asked) = (deferrer.clone(), asked.clone());
					Box::new(move |_, _| {
						let answer = deferrer.defer_turn().map_err(|error| error.to_string())?;
						asked.try_send(answer).map_err(|error| error.to_string())?;
						Ok(crate::Argument::Void)
					})
				})
				.unwrap();
			let ending = connect_ending(&client, &server, LAST).await;
			let ask = ending.accepted.fetch("ask").await.unwrap();
			let asking = ending.accepted.send(&ask, "ask", &[]);
			let _unanswered = answers.recv().await.unwrap();
			ending.end.set(End::Together);
			ending.dialed.fetch(LAST).await.unwrap();
			let mut closing = std::pin::pin!(ending.accepted.close(crate::PendingWork::Finish { grace: None }));
			tokio::time::timeout(Duration::from_secs(1), &mut closing)
				.await
				.expect_err("the close has a call to wait for");
			assert!(!ending.accepted.shared.close_delivered(), "the close did not wait");
			ending.turn(End::Broken);
			tokio::time::timeout(Duration::from_secs(20), &mut closing)
				.await
				.expect("the close never returned after the failed read")
				.unwrap();
			asking.await.unwrap_err();
			server.close(crate::PendingWork::Cancel).await.unwrap();
			client.close(crate::PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// The reply to the partner's call fills the queue ahead of the partner's
/// answer, and the partner never reads that reply.
#[tokio::test(start_paused = true)]
async fn a_held_answer_settles_while_the_partner_reads_nothing() {
	LocalSet::new()
		.run_until(async {
			let (server, client) = (limited_host(), Host::new_host());
			server
				.publish("fill", || Box::new(|_, _| Ok("f".repeat(REPLY).into())))
				.unwrap();
			let (asked, mut answers) = tokio::sync::mpsc::channel(1);
			let deferrer = client.clone();
			client
				.publish("ask", move || {
					let (deferrer, asked) = (deferrer.clone(), asked.clone());
					Box::new(move |_, _| {
						let answer = deferrer.defer_turn().map_err(|error| error.to_string())?;
						asked.try_send(answer).map_err(|error| error.to_string())?;
						Ok(crate::Argument::Void)
					})
				})
				.unwrap();
			let ending = connect_ending(&client, &server, LAST).await;
			let fill = ending.dialed.fetch("fill").await.unwrap();
			let ask = ending.accepted.fetch("ask").await.unwrap();
			let asking = ending.accepted.send(&ask, "ask", &[]);
			let mut answer = answers.recv().await.unwrap();
			ending.end.set(End::Unread);
			let mut filling = std::pin::pin!(ending.dialed.send(&fill, "fill", &[]).into_future());
			answer.fulfill(&LAST.into()).unwrap();
			tokio::select! {
				biased;
				reply = &mut filling => panic!("the partner read the reply: {reply:?}"),
				answered = tokio::time::timeout(Duration::from_secs(1), asking) => {
					let answered = answered.expect("the answer waited for the partner to read");
					assert_eq!(answered.unwrap(), LAST.into());
				}
			}
			// The unread reply misses the close deadline, which other tests cover.
			let _ = server.close(crate::PendingWork::Cancel).await;
			client.close(crate::PendingWork::Cancel).await.unwrap();
		})
		.await;
}
