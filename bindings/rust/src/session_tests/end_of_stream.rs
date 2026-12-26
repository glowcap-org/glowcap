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

#[tokio::test]
async fn a_write_that_fails_after_the_end_fails_serve() {
	LocalSet::new()
		.run_until(async {
			let mut burst = burst(End::Gone).await;
			let failure = burst.ending.accepted.serve().await.unwrap_err();
			assert_eq!(failure.kind(), ErrorKind::Io, "{failure}");
			assert!(failure.to_string().contains("the partner is gone"), "{failure}");
			assert_eq!(burst.ending.accepted.closed().await.unwrap_err(), failure);
			(&mut burst.reply).await.unwrap().unwrap_err();
			burst.close().await;
		})
		.await;
}

/// The missed deadline is the cause. The Host's report of the frames it still
/// held follows it, and there is none when the writer had taken them all.
#[tokio::test(start_paused = true)]
async fn frames_unread_at_the_close_deadline_fail_serve() {
	LocalSet::new()
		.run_until(async {
			for end in [End::Stalled, End::Unflushed] {
				let burst = burst(end).await;
				let deadline = Duration::from_millis(sys::DRIVER_TRANSPORT_CLOSE_MS as u64);
				let started = tokio::time::Instant::now();
				let failure = tokio::time::timeout(deadline * 4, burst.ending.accepted.serve())
					.await
					.expect("the unread frames outlived the close deadline")
					.unwrap_err();
				assert!(started.elapsed() < deadline * 3 / 2, "{:?}", started.elapsed());
				assert_eq!(failure.code(), sys::ERR_TIMEOUT, "{failure}");
				let discarded = failure.secondary_errors().iter().any(|later| {
					later.code() == sys::ERR_SESSION && later.to_string().contains("QueuedOutputDiscarded")
				});
				assert_eq!(discarded, end == End::Stalled, "{failure:?}");
				burst.close().await;
			}
		})
		.await;
}
