//! A failed action drain is the Host's failure. The Host records it once and
//! repeats the drain, and only a session that is ending waits for a limited
//! time. The tests run on Tokio's paused clock, so no retry waits in real time.
use super::ending_stream::{End, Ending, connect_ending};
use super::support::*;
use crate::{Argument, PendingWork};

const LAST: &str = "failed-drain";
const DEADLINE: Duration = Duration::from_millis(sys::DRIVER_TRANSPORT_CLOSE_MS as u64);
const RETRY: Duration = Duration::from_millis(sys::DRIVER_MEMORY_RETRY_MS as u64);

/// Fail every drain of `host`: it refuses to release an unknown reference,
/// which stays at the head of the queue.
fn fail_drains(host: &Host) {
	host.shared().gc_pending.borrow_mut().push_front(u64::MAX);
}

fn mend_drains(host: &Host) {
	host.shared().gc_pending.borrow_mut().retain(|token| *token != u64::MAX);
}

/// The Host lists one failed drain and holds nothing for a later verb.
fn assert_recorded_once(host: &Host) {
	let failures = host.take_failures().unwrap();
	assert_eq!(failures.len(), 1, "{failures:?}");
	assert_eq!(failures[0].operation, "host.drain");
	assert_eq!(failures[0].scope, crate::FailureScope::Host);
	assert_eq!(host.shared().take_background_failure(), None);
}

async fn connected() -> (Host, Host, Ending) {
	let (server, client) = (Host::new_host(), Host::new_host());
	server.publish(LAST, || Box::new(|_, _| Ok("here".into()))).unwrap();
	client.publish("inbox", || Box::new(|_, _| Ok(Argument::Void))).unwrap();
	let ending = connect_ending(&client, &server, LAST).await;
	(server, client, ending)
}

async fn close(server: Host, client: Host) {
	// The server Host may retain the failure the test already asserted.
	let _ = server.close(PendingWork::Cancel).await;
	client.close(PendingWork::Cancel).await.unwrap();
}

/// The call is fed while the drain fails, for longer than any close may take.
/// Its answer leaves with the first try that works.
#[tokio::test(start_paused = true)]
async fn an_open_session_waits_out_any_number_of_failed_drains() {
	LocalSet::new()
		.run_until(async {
			let (server, client, ending) = connected().await;
			let target = ending.dialed.fetch(LAST).await.unwrap();
			fail_drains(&server);
			let mut asking = ending.dialed.send(&target, "ask", &[]).into_future();
			tokio::time::timeout(DEADLINE * 3 + RETRY / 2, &mut asking)
				.await
				.expect_err("the Host could not drain");
			assert!(ending.accepted.is_open(), "a failed drain ended an open session");
			mend_drains(&server);
			let mended = tokio::time::Instant::now();
			assert_eq!(asking.await.unwrap(), "here".into());
			assert!(mended.elapsed() <= RETRY, "{:?}", mended.elapsed());
			assert!(!mended.elapsed().is_zero(), "the retry kept no interval");
			assert_recorded_once(&server);
			ending
				.accepted
				.close(PendingWork::Finish { grace: None })
				.await
				.unwrap();
			server.close(PendingWork::Cancel).await.unwrap();
			client.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// A caller that waits for a drain is woken by a retry that finds nothing to do.
#[tokio::test(start_paused = true)]
async fn a_waiting_caller_is_woken_by_an_idle_retry() {
	LocalSet::new()
		.run_until(async {
			let host = Host::new_host();
			fail_drains(&host);
			assert!(!host.shared().drain_for_session().await);
			mend_drains(&host);
			tokio::time::timeout(RETRY * 2, host.shared().drained()).await.unwrap();
			assert_recorded_once(&host);
			host.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// One session's input meets the failed drain. The verbs of another one, made
/// during the failure and after it, report nothing of it.
#[tokio::test(start_paused = true)]
async fn a_failed_drain_is_not_reported_to_another_session() {
	LocalSet::new()
		.run_until(async {
			let (server, client, ending) = connected().await;
			let other_client = Host::new_host();
			let heard = Rc::new(Cell::new(0));
			let hearing = Rc::clone(&heard);
			other_client
				.publish("inbox", move || {
					let hearing = Rc::clone(&hearing);
					Box::new(move |_, _| {
						hearing.set(hearing.get() + 1);
						Ok(Argument::Void)
					})
				})
				.unwrap();
			let other = connect_ending(&other_client, &server, LAST).await;
			let inbox = other.accepted.fetch("inbox").await.unwrap();
			fail_drains(&server);
			let caller = Rc::clone(&ending.dialed);
			let asking = tokio::task::spawn_local(async move { caller.fetch(LAST).await });
			tokio::time::sleep(DEADLINE).await;
			other.accepted.tell(&inbox, "note", &[]).unwrap();
			let mut fetching = std::pin::pin!(other.accepted.fetch("inbox"));
			tokio::time::timeout(RETRY * 2, &mut fetching)
				.await
				.expect_err("the Host could not drain");
			mend_drains(&server);
			fetching.await.unwrap();
			asking.await.unwrap().unwrap();
			other.accepted.tell(&inbox, "note", &[]).unwrap();
			other.accepted.fetch("inbox").await.unwrap();
			assert_eq!(heard.get(), 2);
			assert_recorded_once(&server);
			server.close(PendingWork::Cancel).await.unwrap();
			client.close(PendingWork::Cancel).await.unwrap();
			other_client.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// A handshake waits out the failure for its first frame, and its own deadline
/// is the only bound on the wait. The partner is silent in the second case.
#[tokio::test(start_paused = true)]
async fn a_handshake_keeps_its_own_deadline_through_failed_drains() {
	LocalSet::new()
		.run_until(async {
			let locator = crate::Locator::bare(crate::abi_constants::TRANSPORT_TCP, "127.0.0.1:9016");
			let budget = DEADLINE * 2;
			let (server, client) = (Host::new_host(), Host::new_host());
			server.set_advertised_locator(&locator).unwrap();
			fail_drains(&client);
			let (left, right) = tokio::io::duplex(1 << 16);
			let started = tokio::time::Instant::now();
			let (dialed, accepted, ()) = tokio::join!(
				Session::dial_over(&client, &locator, left, Some(budget)),
				Session::accept_over(&server, "tcp", "127.0.0.1:9016", "127.0.0.1:9016", right, Some(budget)),
				async {
					tokio::time::sleep(DEADLINE * 3 / 2).await;
					mend_drains(&client);
				},
			);
			let (dialed, _accepted) = (dialed.unwrap(), accepted.unwrap());
			assert!(dialed.is_open());
			assert!(started.elapsed() >= DEADLINE * 3 / 2, "{:?}", started.elapsed());
			assert_recorded_once(&client);
			close(server, client).await;

			let client = Host::new_host();
			fail_drains(&client);
			let (left, _silent) = tokio::io::duplex(1 << 16);
			let started = tokio::time::Instant::now();
			let failure = Session::dial_over(&client, &locator, left, Some(budget))
				.await
				.err()
				.expect("the partner is silent");
			assert_eq!(failure.code(), sys::ERR_TIMEOUT, "{failure:?}");
			assert!(started.elapsed() >= budget, "{:?}", started.elapsed());
			assert!(started.elapsed() <= budget + RETRY, "{:?}", started.elapsed());
			mend_drains(&client);
			assert_recorded_once(&client);
			client.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// The partner ended its stream, so the session waits for the drain only as
/// long as a close may take.
#[tokio::test(start_paused = true)]
async fn an_ended_stream_waits_for_the_drain_until_the_close_deadline() {
	LocalSet::new()
		.run_until(async {
			for mended in [true, false] {
				let (server, client, ending) = connected().await;
				let inbox = ending.accepted.fetch("inbox").await.unwrap();
				ending.end.set(End::Reading);
				fail_drains(&server);
				ending.accepted.tell(&inbox, "note", &[]).unwrap();
				let caller = Rc::clone(&ending.dialed);
				let asking = tokio::task::spawn_local(async move { caller.fetch(LAST).await });
				let started = tokio::time::Instant::now();
				let mut serving = std::pin::pin!(ending.accepted.serve());
				tokio::time::timeout(DEADLINE / 2, &mut serving)
					.await
					.expect_err("the session closed while its Host could not drain");
				if mended {
					mend_drains(&server);
					serving.await.unwrap();
					asking.await.unwrap().unwrap();
				} else {
					let failure = serving.await.unwrap_err();
					assert_eq!(failure.code(), sys::ERR_TIMEOUT, "{failure:?}");
					let later: Vec<_> = failure.secondary_errors().iter().map(ToString::to_string).collect();
					assert_eq!(later.len(), 1, "{failure:?}");
					assert!(later[0].contains("QueuedOutputDiscarded"), "{failure:?}");
					assert!(started.elapsed() <= DEADLINE + RETRY, "{:?}", started.elapsed());
					asking.await.unwrap().unwrap_err();
					mend_drains(&server);
				}
				assert_recorded_once(&server);
				close(server, client).await;
			}
		})
		.await;
}

/// The session ended and its CLOSE waits in the Host. A finish first has its
/// own grace, which the Host measures on the real clock.
#[tokio::test(start_paused = true)]
async fn an_undelivered_close_is_bounded_by_the_close_deadline() {
	LocalSet::new()
		.run_until(async {
			for pending in [
				PendingWork::Cancel,
				PendingWork::Finish {
					grace: Some(Duration::from_millis(20)),
				},
			] {
				for whole_host in [false, true] {
					let at = format!("{pending:?} whole_host={whole_host}");
					let (server, client, ending) = connected().await;
					let waiting = Rc::clone(&ending.accepted.shared);
					fail_drains(&server);
					let fetch = tokio::task::spawn_local(async move { Session::view(waiting).fetch("inbox").await });
					super::end_of_stream::next_turn().await;
					let started = tokio::time::Instant::now();
					let closer = server.clone();
					let closing_one = Session::view(Rc::clone(&ending.accepted.shared));
					let closing = tokio::task::spawn_local(async move {
						if whole_host {
							closer.close(pending).await
						} else {
							closing_one.close(pending).await
						}
					});
					super::end_of_stream::next_turn().await;
					std::thread::sleep(Duration::from_millis(25));
					let failure = tokio::time::timeout(DEADLINE * 2, ending.accepted.closed())
						.await
						.expect(&at)
						.unwrap_err();
					assert_eq!(failure.code(), sys::ERR_TIMEOUT, "{at}: {failure:?}");
					assert!(started.elapsed() >= DEADLINE, "{at}: {:?}", started.elapsed());
					mend_drains(&server);
					fetch.await.unwrap().unwrap_err();
					let failure = closing.await.unwrap().unwrap_err();
					assert_eq!(failure.code(), sys::ERR_TIMEOUT, "{at}: {failure:?}");
					close(server, client).await;
				}
			}
		})
		.await;
}

/// A Host whose drain fails while it closes finishes once a drain works.
#[tokio::test(start_paused = true)]
async fn a_failed_drain_does_not_fail_the_close_of_its_host() {
	LocalSet::new()
		.run_until(async {
			let (server, client, ending) = connected().await;
			fail_drains(&server);
			let mut closing = std::pin::pin!(server.close(PendingWork::Finish { grace: None }));
			tokio::time::timeout(DEADLINE / 2, &mut closing)
				.await
				.expect_err("the Host closed without its last drain");
			mend_drains(&server);
			closing.await.unwrap();
			ending.accepted.closed().await.unwrap();
			client.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}
