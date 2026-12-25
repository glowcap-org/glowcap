//! A partner that ends its stream still reads what the session owes it, so
//! the session writes everything it queued before it closes.
use super::ending_stream::{End, Ending, connect_ending};
use super::support::*;

/// The verb of the partner's last call.
const LAST_CALL: &str = "burst-last";

/// The tells that call queues ahead of its reply.
const TELLS: usize = 5;

/// Two Hosts whose server answers a call by telling each inbox the caller
/// passed and then replying.
struct Burst {
	server: Host,
	client: Host,
	ending: Ending,
	notes: Rc<Cell<usize>>,
	reply: tokio::task::JoinHandle<crate::Result<crate::Argument>>,
}

/// Make the partner's last call and end its stream with the same read.
async fn burst(end: End) -> Burst {
	let (server, client) = (Host::new_host(), Host::new_host());
	let teller = server.clone();
	server
		.publish("burst", move || {
			let teller = teller.clone();
			Box::new(move |_, args| {
				for inbox in args {
					let inbox = Ref::try_from(inbox).map_err(|()| "burst needs inboxes".to_string())?;
					teller.tell(&inbox, "note", &[]).map_err(|error| error.to_string())?;
				}
				Ok("done".into())
			})
		})
		.unwrap();
	let ending = connect_ending(&client, &server, LAST_CALL).await;
	let notes = Rc::new(Cell::new(0));
	let heard = Rc::clone(&notes);
	let inbox = ending
		.dialed
		.spawn(move |_, _| {
			heard.set(heard.get() + 1);
			Ok(crate::Argument::Void)
		})
		.unwrap();
	let target = ending.dialed.fetch("burst").await.unwrap();
	ending.end.set(end);
	let caller = Rc::clone(&ending.dialed);
	let reply =
		tokio::task::spawn_local(async move { caller.send(&target, LAST_CALL, &vec![(&inbox).into(); TELLS]).await });
	Burst {
		server,
		client,
		ending,
		notes,
		reply,
	}
}

impl Burst {
	async fn close(self) {
		// The server Host may retain the failure the test already asserted.
		let _ = self.server.close(crate::PendingWork::Cancel).await;
		self.client.close(crate::PendingWork::Cancel).await.unwrap();
	}
}

#[tokio::test]
async fn every_queued_frame_reaches_a_partner_that_ended_its_stream() {
	LocalSet::new()
		.run_until(async {
			for observed in [true, false] {
				let mut burst = burst(End::Reading).await;
				let mut serving = Box::pin(burst.ending.accepted.serve());
				if observed {
					serving.await.unwrap();
				} else {
					// A dropped serve future gives up only its observation.
					std::future::poll_fn(|cx| {
						assert!(std::future::Future::poll(serving.as_mut(), cx).is_pending());
						std::task::Poll::Ready(())
					})
					.await;
					drop(serving);
					burst.ending.accepted.closed().await.unwrap();
				}
				let reply = (&mut burst.reply).await.unwrap();
				assert_eq!(reply.unwrap(), "done".into());
				assert_eq!(burst.notes.get(), TELLS, "the partner lost a tell");
				burst.close().await;
			}
		})
		.await;
}

/// Each answer takes the session to its high-water mark, so the input behind
/// it is served only as the answers before it are written.
#[tokio::test]
async fn output_a_drain_produces_after_the_end_is_written_too() {
	LocalSet::new()
		.run_until(async {
			let (server, client) = (Host::new_host(), Host::new_host());
			server
				.set_session_limits(crate::SessionLimitOptions {
					outbound_high_water_bytes: 1,
					..Default::default()
				})
				.unwrap();
			let names: Vec<_> = (0..6).map(|index| format!("name-{index}")).collect();
			for name in &names {
				server.publish(name, || Box::new(|_, _| Ok("here".into()))).unwrap();
			}
			let ending = connect_ending(&client, &server, "name-5").await;
			ending.end.set(End::Reading);
			let fetches: Vec<_> = names
				.into_iter()
				.map(|name| {
					let dialed = Rc::clone(&ending.dialed);
					tokio::task::spawn_local(async move { dialed.fetch(&name).await })
				})
				.collect();
			ending.accepted.serve().await.unwrap();
			for fetch in fetches {
				fetch.await.unwrap().unwrap();
			}
			server.close(crate::PendingWork::Cancel).await.unwrap();
			client.close(crate::PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// A tell goes out at each scheduler turn between the end of the stream and the
/// close, so the last one falls just before the transport is reported closed.
#[tokio::test]
async fn a_tell_the_ending_session_accepts_is_written() {
	LocalSet::new()
		.run_until(async {
			let mut turns = 0;
			// A local task takes its turns in the queue the session's tasks share.
			while tokio::task::spawn_local(tell_after(turns)).await.unwrap() {
				turns += 1;
			}
			assert!(turns > 1, "no tell followed the end of the stream");
		})
		.await;
}

/// Let every task that is ready run once. `yield_now` waits longer, until the
/// `LocalSet` has run a whole batch of turns.
pub(super) async fn next_turn() {
	let mut yielded = false;
	std::future::poll_fn(|cx| {
		if std::mem::replace(&mut yielded, true) {
			return std::task::Poll::Ready(());
		}
		cx.waker().wake_by_ref();
		std::task::Poll::Pending
	})
	.await;
}

/// End the stream, tell the partner `turns` scheduler turns later unless the
/// session has closed, and return whether the tell went out.
async fn tell_after(turns: usize) -> bool {
	let (server, client) = (Host::new_host(), Host::new_host());
	server
		.publish(LAST_CALL, || Box::new(|_, _| Ok("here".into())))
		.unwrap();
	let heard = Rc::new(Cell::new(0));
	let hearing = Rc::clone(&heard);
	client
		.publish("inbox", move || {
			let hearing = Rc::clone(&hearing);
			Box::new(move |_, _| {
				hearing.set(hearing.get() + 1);
				Ok(crate::Argument::Void)
			})
		})
		.unwrap();
	let ending = connect_ending(&client, &server, LAST_CALL).await;
	let inbox = ending.accepted.fetch("inbox").await.unwrap();
	ending.end.set(End::Reading);
	let last = tokio::task::spawn_local({
		let dialed = Rc::clone(&ending.dialed);
		async move { dialed.fetch(LAST_CALL).await }
	});
	for _ in 0..turns {
		next_turn().await;
	}
	let open = !ending.accepted.shared.closing.get();
	if open {
		server.tell(&inbox, "note", &[]).unwrap();
	}
	let served = ending.accepted.serve().await;
	assert!(served.is_ok(), "after {turns} turns: {served:?}");
	last.await.unwrap().unwrap();
	// The partner's own late write may fail against the closed stream.
	let _ = ending.dialed.serve().await;
	assert_eq!(heard.get(), usize::from(open), "after {turns} turns");
	server.close(crate::PendingWork::Cancel).await.unwrap();
	client.close(crate::PendingWork::Cancel).await.unwrap();
	open
}

/// The failed write is the cause, and the frames behind it that the Host
/// discarded are its consequence.
#[tokio::test]
async fn a_write_that_fails_after_the_end_fails_serve() {
	LocalSet::new()
		.run_until(async {
			let mut burst = burst(End::Gone).await;
			let failure = burst.ending.accepted.serve().await.unwrap_err();
			assert_eq!(failure.kind(), ErrorKind::Io, "{failure}");
			assert!(failure.to_string().contains("the partner is gone"), "{failure}");
			let later: Vec<_> = failure.secondary_errors().iter().map(ToString::to_string).collect();
			assert_eq!(later.len(), 1, "{failure:?}");
			assert!(later[0].contains("QueuedOutputDiscarded"), "{failure:?}");
			assert_eq!(burst.ending.accepted.closed().await.unwrap_err(), failure);
			(&mut burst.reply).await.unwrap().unwrap_err();
			burst.close().await;
		})
		.await;
}

/// The missed deadline is the cause. The Host's report of the frames that were
/// not written and flushed by then follows it.
#[tokio::test(start_paused = true)]
async fn frames_unread_at_the_close_deadline_fail_serve() {
	LocalSet::new()
		.run_until(async {
			for end in [End::Stalled, End::Unflushed] {
				let mut burst = burst(end).await;
				let deadline = Duration::from_millis(sys::DRIVER_TRANSPORT_CLOSE_MS as u64);
				let started = tokio::time::Instant::now();
				let failure = tokio::time::timeout(deadline * 4, burst.ending.accepted.serve())
					.await
					.expect("the unread frames outlived the close deadline")
					.unwrap_err();
				assert!(started.elapsed() < deadline * 3 / 2, "{:?}", started.elapsed());
				assert_eq!(failure.code(), sys::ERR_TIMEOUT, "{failure}");
				// The writer has also ended its pass once the reply settles.
				// The transport that finished no flush still delivered it.
				let reply = (&mut burst.reply).await.unwrap();
				assert_eq!(reply.is_ok(), end == End::Unflushed, "{reply:?}");
				let settled = burst.ending.accepted.closed().await.unwrap_err();
				for failure in [failure, settled] {
					let later: Vec<_> = failure.secondary_errors().iter().map(ToString::to_string).collect();
					assert_eq!(later.len(), 1, "{failure:?}");
					assert!(later[0].contains("QueuedOutputDiscarded"), "{failure:?}");
				}
				burst.close().await;
			}
		})
		.await;
}

/// An object that keeps sending to itself keeps an action drain going. The
/// drains after the end of the stream share the close deadline with the writes.
#[tokio::test(start_paused = true)]
async fn a_drain_that_keeps_going_after_the_end_stops_at_the_close_deadline() {
	LocalSet::new()
		.run_until(async {
			let burst = burst(End::Stalled).await;
			let deadline = Duration::from_millis(sys::DRIVER_TRANSPORT_CLOSE_MS as u64);
			tokio::time::sleep(deadline / 5).await;
			let shared = Rc::clone(&burst.ending.accepted.shared);
			assert!(!shared.closing.get(), "the writes left still have time");
			let running = Rc::new(Cell::new(true));
			let own: Rc<std::cell::RefCell<Option<Ref>>> = Rc::default();
			let looping = burst
				.server
				.spawn({
					let (host, own, running) = (burst.server.clone(), Rc::clone(&own), Rc::clone(&running));
					move |_, _| {
						if let Some(own) = own.borrow().as_ref().filter(|_| running.get()) {
							host.tell(own, "again", &[]).map_err(|error| error.to_string())?;
						}
						Ok(crate::Argument::Void)
					}
				})
				.unwrap();
			*own.borrow_mut() = Some(looping.clone());
			burst.server.tell(&looping, "again", &[]).unwrap();
			burst.ending.turn(End::Reading);
			// The looping drain keeps the runtime busy, so the paused clock
			// moves only when the test moves it.
			for _ in 0..3 {
				tokio::time::advance(deadline / 2).await;
			}
			assert!(shared.closing.get(), "the drain outlived the close deadline");
			running.set(false);
			own.borrow_mut().take();
			let failure = shared.terminal_result().unwrap_err();
			assert_eq!(failure.code(), sys::ERR_TIMEOUT, "{failure}");
			burst.close().await;
		})
		.await;
}

/// A failure a detached task left with the Host waits for the Host's own
/// observers, whichever session drains next.
#[tokio::test]
async fn a_failure_the_host_holds_is_not_charged_to_an_ending_session() {
	LocalSet::new()
		.run_until(async {
			let mut burst = burst(End::Reading).await;
			let held = crate::Error::with_detail(sys::ERR_IO, "another session's dial failed".into());
			burst.server.shared().record_background_failure(held.clone());
			burst.ending.accepted.serve().await.unwrap();
			assert_eq!((&mut burst.reply).await.unwrap().unwrap(), "done".into());
			assert_eq!(burst.notes.get(), TELLS, "the partner lost a tell");
			let closed = burst.server.close(crate::PendingWork::Cancel).await.unwrap_err();
			assert!(
				closed.to_string().contains("another session's dial failed"),
				"{closed:?}"
			);
			burst.client.close(crate::PendingWork::Cancel).await.unwrap();
		})
		.await;
}
