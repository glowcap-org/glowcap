//! A failed action drain is the Host's failure. The Host records it once and
//! repeats the drain, and only a session that is ending waits for a limited
//! time. The tests run on Tokio's paused clock, so no retry waits in real time.
use super::ending_stream::{End, Ending, connect_ending};
use super::support::*;
use crate::{Argument, PendingWork};

const LAST: &str = "failed-drain";
const DEADLINE: Duration = Duration::from_millis(sys::HOST_TRANSPORT_CLOSE_MS as u64);
const RETRY: Duration = Duration::from_millis(sys::HOST_MEMORY_RETRY_MS as u64);

/// Fail every drain of `host` as one without memory fails.
fn fail_drains(host: &Host) {
	host.shared().kicks.starved.set(true);
}

fn mend_drains(host: &Host) {
	host.shared().kicks.starved.set(false);
}

/// The Host lists one failed drain and holds nothing for a later verb.
fn assert_recorded_once(host: &Host) {
	let failures = host.take_failures().unwrap();
	assert_eq!(failures.len(), 1, "{failures:?}");
	assert_eq!(failures[0].operation, "host.drain");
	assert_eq!(failures[0].scope, crate::FailureScope::Host);
}

async fn connected() -> (Host, Host, Ending) {
	let (server, client) = (Host::new_host(), Host::new_host());
	server.publish(LAST, || Box::new(|_, _| Ok("here".into()))).unwrap();
	client.publish("inbox", || Box::new(|_, _| Ok(Argument::Void))).unwrap();
	let ending = connect_ending(&client, &server, LAST).await;
	(server, client, ending)
}

async fn close(server: Host, client: Host) {
	server.close(PendingWork::Cancel).await.unwrap();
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
			assert!(!host.shared().drive().await);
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
					let host_closed = server.close(PendingWork::Cancel).await;
					assert_eq!(host_closed.err(), whole_host.then_some(failure), "{at}");
					client.close(PendingWork::Cancel).await.unwrap();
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

/// The read fails while a frame is in flight and the Host cannot deliver the
/// CLOSE. That write goes on, so a close the Host calls clean is clean, and the
/// close deadline bounds the wait for the drain.
#[tokio::test(start_paused = true)]
async fn a_failed_read_leaves_the_write_in_flight_through_failed_drains() {
	LocalSet::new()
		.run_until(async {
			for pending in [PendingWork::Cancel, PendingWork::Finish { grace: None }] {
				for mended in [true, false] {
					let at = format!("{pending:?} mended={mended}");
					let (server, client, ending) = if pending == PendingWork::Cancel {
						super::lost_write::writing().await
					} else {
						// A release is the frame in flight, which a finish does not owe.
						let (server, client, ending, inbox) = super::lost_write::idle().await;
						ending.turn(End::Unread);
						drop(inbox);
						tokio::time::sleep(Duration::from_secs(1)).await;
						assert!(ending.stalled.get(), "{at}: no write waits");
						(server, client, ending)
					};
					let serving = ending.accepted.serve();
					fail_drains(&server);
					let started = tokio::time::Instant::now();
					let mut closing = std::pin::pin!(ending.accepted.close(pending));
					tokio::time::timeout(DEADLINE / 5, &mut closing)
						.await
						.expect_err("the Host could not drain");
					ending.turn(End::Broken);
					tokio::time::timeout(DEADLINE / 5, &mut closing)
						.await
						.expect_err("the Host could not drain");
					ending.turn(End::Severed);
					if mended {
						tokio::time::timeout(DEADLINE / 5, &mut closing)
							.await
							.expect_err("the Host could not drain");
						mend_drains(&server);
						closing.await.expect(&at);
						serving.await.expect(&at);
					} else {
						let failure = closing.await.expect_err(&at);
						assert_eq!(failure.code(), sys::ERR_TIMEOUT, "{at}: {failure:?}");
						assert_eq!(failure.secondary_errors(), [], "{at}: {failure:?}");
						assert_eq!(serving.await.unwrap_err(), failure, "{at}");
						assert!(started.elapsed() <= DEADLINE + RETRY, "{at}: {:?}", started.elapsed());
						mend_drains(&server);
					}
					assert_recorded_once(&server);
					close(server, client).await;
				}
			}
		})
		.await;
}

/// A handle outside the binding's own count spends an occurrence's retain. The
/// Host refuses that occurrence's release for good, and goes on.
#[tokio::test(start_paused = true)]
async fn a_release_refused_for_good_stops_no_other_work() {
	LocalSet::new()
		.run_until(async {
			let (server, client, ending) = connected().await;
			let inbox = ending.accepted.fetch("inbox").await.unwrap();
			ending.accepted.release(&crate::Ref::bare_id(inbox.id())).unwrap();
			drop(inbox);
			for _ in 0..2 {
				tokio::time::timeout(RETRY / 2, ending.accepted.fetch("inbox"))
					.await
					.expect("the refused release holds the Host's work")
					.unwrap();
			}
			let failures = server.take_failures().unwrap();
			assert_eq!(failures.len(), 1, "{failures:?}");
			assert_eq!(failures[0].operation, "host.release");
			server.close(PendingWork::Cancel).await.unwrap();
			client.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// A release the Host has no memory for waits for a later drain. It is no
/// failure of the Host, and holds back no other work meanwhile.
#[tokio::test(start_paused = true)]
async fn a_release_without_memory_waits_and_stops_no_other_work() {
	LocalSet::new()
		.run_until(async {
			let (server, client, ending) = connected().await;
			let inbox = ending.accepted.fetch("inbox").await.unwrap();
			server.shared().kicks.release_starved.set(true);
			drop(inbox);
			assert!(server.shared().drain().await.unwrap(), "the drain did not finish");
			let again = tokio::time::timeout(RETRY / 2, ending.accepted.fetch("inbox"))
				.await
				.expect("the refused release holds the Host's work")
				.unwrap();
			assert!(crate::gc::parked(&server.shared()));
			server.shared().kicks.release_starved.set(false);
			assert!(server.shared().drain().await.unwrap());
			assert!(!crate::gc::parked(&server.shared()), "no drain made the release");
			let failures = server.take_failures().unwrap();
			assert!(failures.is_empty(), "{failures:?}");
			drop(again);
			server.close(PendingWork::Cancel).await.unwrap();
			client.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// Nothing else runs on an idle Host, so it tries a kept release again itself,
/// once an interval. The partner hears of the release that works.
#[tokio::test(start_paused = true)]
async fn an_idle_host_tries_a_kept_release_again() {
	idle_release(false).await;
}

#[tokio::test(start_paused = true)]
async fn an_explicit_release_reaches_an_idle_partner() {
	idle_release(true).await;
}

async fn idle_release(explicit: bool) {
	struct Freed(Rc<Cell<bool>>);
	impl Drop for Freed {
		fn drop(&mut self) {
			self.0.set(true);
		}
	}
	LocalSet::new()
		.run_until(async {
			let (server, client, ending) = connected().await;
			let held = Rc::new(std::cell::RefCell::new(None));
			let holding = Rc::clone(&held);
			server
				.publish("keep", move || {
					let holding = Rc::clone(&holding);
					Box::new(move |_, args| {
						*holding.borrow_mut() = Some(Ref::try_from(&args[0]).unwrap());
						Ok(Argument::Void)
					})
				})
				.unwrap();
			let keep = ending.dialed.fetch("keep").await.unwrap();
			let freed = Rc::new(Cell::new(false));
			let lent = Freed(Rc::clone(&freed));
			let actor = ending
				.dialed
				.spawn(move |_, _| {
					let _lent = &lent;
					Ok(Argument::Void)
				})
				.unwrap();
			ending.dialed.send(&keep, "ask", &[(&actor).into()]).await.unwrap();
			drop(actor);
			tokio::time::sleep(RETRY).await;
			let held = held.take().unwrap();
			let shared = server.shared();
			if explicit {
				server.release(&held).unwrap();
				tokio::time::sleep(RETRY).await;
			} else {
				shared.kicks.release_starved.set(true);
				drop(held);
				tokio::time::sleep(RETRY * 3 + RETRY / 2).await;
				assert!(crate::gc::parked(&shared));
				assert!(shared.drain().await.unwrap(), "a kept release pauses the drains");
				assert!(crate::gc::parked(&shared));
				shared.kicks.release_starved.set(false);
				tokio::time::sleep(RETRY / 4).await;
				assert!(crate::gc::parked(&shared), "tried before its interval");
				tokio::time::sleep(RETRY).await;
				assert!(!crate::gc::parked(&shared), "never tried again");
			}
			// The partner frees an actor nothing holds at the end of a later turn.
			let local = ending.dialed.spawn(|_, _| Ok(Argument::Void)).unwrap();
			ending.dialed.send(&local, "run", &[]).await.unwrap();
			assert!(freed.get(), "the partner never heard of the release");
			assert!(!shared.kicks.tick.get(), "the tick outlived its work");
			let failures = server.take_failures().unwrap();
			assert!(failures.is_empty(), "{failures:?}");
			server.close(PendingWork::Cancel).await.unwrap();
			client.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// The same on a Host that a driver loop owns, whose drain is a step.
#[tokio::test]
async fn a_release_without_memory_waits_on_a_driver_loop() {
	LocalSet::new()
		.run_until(async {
			let server = listen("127.0.0.1:0").await.unwrap();
			let locator = tcp::locator("127.0.0.1", server.port().unwrap());
			let (session, peer) = tokio::join!(connect(&locator, ConnectOptions::default()), server.accept());
			let (session, peer) = (session.unwrap(), peer.unwrap());
			let host = Rc::clone(&session.shared.host);
			let idle = session.spawn(|_, _| Ok(Argument::Void)).unwrap();
			let echo = session.spawn(|_, _| Ok("here".into())).unwrap();
			host.kicks.release_starved.set(true);
			drop(idle);
			let answer = tokio::time::timeout(DEADLINE, session.send(&echo, "ask", &[]))
				.await
				.expect("the refused release holds the Host's work");
			assert_eq!(answer.unwrap(), "here".into());
			assert!(host.drain().await.unwrap(), "the drain did not finish");
			assert!(crate::gc::parked(&host));
			host.kicks.release_starved.set(false);
			tokio::time::sleep(RETRY * 2).await;
			assert!(!crate::gc::parked(&host), "never tried again");
			let failure = host.retained_context().next_failure().unwrap();
			assert!(failure.is_none(), "{failure:?}");
			session.close(PendingWork::Cancel).await.unwrap();
			peer.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// The Host refuses some releases while a behavior runs, so what one drops
/// waits for the drain after it, whichever verbs it calls next.
#[tokio::test(start_paused = true)]
async fn a_behavior_that_drops_a_promise_and_calls_on_fails_no_release() {
	LocalSet::new()
		.run_until(async {
			let (server, client) = (Host::new_host(), Host::new_host());
			let heard = Rc::new(Cell::new(0));
			let hearing = Rc::clone(&heard);
			client
				.publish("inbox", move || {
					let hearing = Rc::clone(&hearing);
					Box::new(move |_, _| {
						hearing.set(hearing.get() + 1);
						Ok(Argument::Void)
					})
				})
				.unwrap();
			let held = Rc::new(std::cell::RefCell::new(None));
			let holding = Rc::clone(&held);
			server
				.publish(LAST, move || {
					let holding = Rc::clone(&holding);
					Box::new(move |_, _| {
						let (promise, inbox) = holding.borrow_mut().take().expect("one call");
						drop(promise);
						let session = crate::current_session().unwrap().expect("a session");
						session.tell(&inbox, "note", &[]).map_err(|error| error.to_string())?;
						Ok("here".into())
					})
				})
				.unwrap();
			let ending = connect_ending(&client, &server, LAST).await;
			let inbox = ending.accepted.fetch("inbox").await.unwrap();
			let target = ending.dialed.fetch(LAST).await.unwrap();
			*held.borrow_mut() = Some((ending.accepted.send(&inbox, "ask", &[]), inbox));
			let asking = ending.dialed.send(&target, "ask", &[]);
			assert_eq!(asking.await.unwrap(), "here".into());
			ending.dialed.fetch(LAST).await.unwrap();
			tokio::time::sleep(RETRY / 2).await;
			assert_eq!(heard.get(), 2);
			let failures = server.take_failures().unwrap();
			assert!(failures.is_empty(), "{failures:?}");
			server.close(PendingWork::Cancel).await.unwrap();
			client.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// The Host frees an actor in a callback, which drops what its behavior holds.
/// A verb called from there makes no release, and the drain after it makes all.
#[tokio::test(start_paused = true)]
async fn a_verb_called_while_an_actor_is_freed_fails_no_release() {
	struct Farewell(
		Option<crate::RemotePromise>,
		Rc<crate::session_shared::SessionShared>,
		Rc<Cell<bool>>,
	);
	impl Drop for Farewell {
		fn drop(&mut self) {
			drop(self.0.take());
			assert!(crate::gc::parked(&self.1.host));
			crate::gc::release_parked(&self.1.host);
			self.2.set(true);
		}
	}
	LocalSet::new()
		.run_until(async {
			let (server, client, ending) = connected().await;
			let inbox = ending.accepted.fetch("inbox").await.unwrap();
			let freed = Rc::new(Cell::new(false));
			let asked = ending.accepted.send(&inbox, "ask", &[]);
			let farewell = Farewell(Some(asked), Rc::clone(&ending.accepted.shared), Rc::clone(&freed));
			let actor = ending
				.accepted
				.spawn(move |_, _| {
					let _held = &farewell;
					Ok(Argument::Void)
				})
				.unwrap();
			let other = ending.accepted.spawn(|_, _| Ok(Argument::Void)).unwrap();
			drop(actor);
			// The Host frees an actor nothing holds at the end of a later turn.
			ending.accepted.send(&other, "run", &[]).await.unwrap();
			tokio::time::sleep(RETRY / 2).await;
			assert!(freed.get(), "the actor was not freed: {:?}", server.take_failures());
			assert!(!crate::gc::parked(&server.shared()), "no drain made the release");
			let failures = server.take_failures().unwrap();
			assert!(failures.is_empty(), "{failures:?}");
			close(server, client).await;
		})
		.await;
}

/// A trace sink runs in a callback too, so a verb it calls makes no release.
#[tokio::test(start_paused = true)]
async fn a_verb_called_by_a_trace_sink_fails_no_release() {
	LocalSet::new()
		.run_until(async {
			let (server, client, ending) = connected().await;
			let inbox = ending.accepted.fetch("inbox").await.unwrap();
			let target = ending.dialed.fetch(LAST).await.unwrap();
			// The sink hears of one Host first, and which one does not matter.
			let held = std::cell::RefCell::new(Some([
				(ending.accepted.send(&inbox, "ask", &[]), server.shared()),
				(ending.dialed.send(&target, "ask", &[]), client.shared()),
			]));
			let heard = Rc::new(Cell::new(false));
			let hearing = Rc::clone(&heard);
			let stop = crate::enable_trace(
				Box::new(move |_| {
					for (promise, host) in held.take().into_iter().flatten() {
						drop(promise);
						assert!(crate::gc::parked(&host));
						crate::gc::release_parked(&host);
						hearing.set(true);
					}
				}),
				None,
			);
			assert!(heard.get(), "no Host traced its open session");
			tokio::time::sleep(2 * RETRY).await;
			for host in [&server, &client] {
				assert!(!crate::gc::parked(&host.shared()), "no drain made the release");
				let failures = host.take_failures().unwrap();
				assert!(failures.is_empty(), "{failures:?}");
			}
			stop();
			close(server, client).await;
		})
		.await;
}
