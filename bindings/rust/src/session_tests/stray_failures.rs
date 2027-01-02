//! A dial, a connector, or a session can fail with no caller to tell. The Host
//! lists that failure, and it fails no other work and no close of the Host.
use super::support::*;
use crate::{Argument, PendingWork};

/// A connector whose dial never answers, and whose future panics as it drops.
struct PanicsOnDrop;
impl std::future::Future for PanicsOnDrop {
	type Output = crate::Result<Session>;

	fn poll(self: std::pin::Pin<&mut Self>, _: &mut std::task::Context<'_>) -> std::task::Poll<Self::Output> {
		std::task::Poll::Pending
	}
}
impl Drop for PanicsOnDrop {
	fn drop(&mut self) {
		panic!("the connector's destructor panicked");
	}
}

/// A channel close that fails. It keeps the partner's end, which says nothing.
struct FailingClose(#[expect(dead_code, reason = "held open")] tokio::io::DuplexStream);
impl crate::ChannelClose for FailingClose {
	fn poll_close(&mut self, _: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
		std::task::Poll::Ready(Err(std::io::Error::other("the channel did not close")))
	}
}

/// A channel whose partner says nothing and whose close fails.
fn failing_channel() -> crate::Channel {
	let (stream, partner) = tokio::io::duplex(1 << 16);
	let (reader, writer) = tokio::io::split(stream);
	crate::Channel::byte_stream(reader, writer, FailingClose(partner))
}

fn listed(host: &Host) -> Vec<(String, String)> {
	let failures = host.take_failures().unwrap().into_iter();
	failures
		.map(|failure| (failure.operation, failure.primary_message))
		.collect()
}

async fn closes_clean(host: &Host) {
	for _ in 0..2 {
		host.close(PendingWork::Cancel).await.unwrap();
	}
	assert!(host.shared().raw().is_null(), "the close kept the Host");
	assert!(
		host.shared().sessions.borrow().is_empty(),
		"the close kept a session open"
	);
}

/// The close cancels the dial, and the panic comes while the close runs.
#[tokio::test(start_paused = true)]
async fn a_host_close_that_cancels_a_panicking_connector_releases_the_host() {
	LocalSet::new()
		.run_until(async {
			let connector =
				crate::Connector::new(&[crate::TRANSPORT_TCP], |_, _, _, _, _| Box::pin(PanicsOnDrop)).unwrap();
			let host = Host::new_host();
			host.install_connectors(&[connector]).unwrap();
			let dial = tokio::task::spawn_local({
				let host = host.clone();
				async move { host.enliven("ocapn://127.0.0.1%3A7331.tcp/s/d2lkZ2V0").await }
			});
			tokio::time::sleep(Duration::from_secs(1)).await;
			assert!(!dial.is_finished());
			closes_clean(&host).await;
			dial.await.unwrap().unwrap_err();
			let failures = listed(&host);
			assert!(
				matches!(&failures[..], [(operation, message)]
					if operation == "host.action" && message.contains("destructor panicked")),
				"{failures:?}"
			);
		})
		.await;
}

/// The Host dials for itself, the handshake fails, and so does the close of its
/// channel. A send, a waiting answer, and the Host's close are not its concern.
#[tokio::test(start_paused = true)]
async fn a_failed_dial_fails_no_other_work() {
	LocalSet::new()
		.run_until(async {
			let connector = crate::Connector::new(&[crate::TRANSPORT_TCP], |host, locator, origin, _, budget| {
				Box::pin(async move {
					origin
						.dial_channel(&host, locator, failing_channel(), budget, None)
						.await
				})
			})
			.unwrap();
			let host = Host::new_host();
			host.install_connectors(&[connector]).unwrap();
			let resolver = Rc::new(std::cell::RefCell::new(None));
			let keeping = Rc::clone(&resolver);
			let slow = host
				.spawn({
					let host = host.clone();
					move |_, _| {
						*keeping.borrow_mut() = Some(host.defer_turn().map_err(|error| error.to_string())?);
						Ok(Argument::Void)
					}
				})
				.unwrap();
			let mut waiting = host.send(&slow, "ask", &[]).into_future();
			tokio::time::timeout(Duration::from_secs(1), &mut waiting)
				.await
				.expect_err("the answer is held");

			host.enliven("ocapn://127.0.0.1%3A7331.tcp/s/d2lkZ2V0")
				.await
				.unwrap_err();
			tokio::time::sleep(Duration::from_secs(1)).await;
			let heard = Rc::new(Cell::new(0));
			let hearing = Rc::clone(&heard);
			let ear = host
				.spawn(move |_, _| {
					hearing.set(hearing.get() + 1);
					Ok(Argument::Void)
				})
				.unwrap();
			host.tell(&ear, "note", &[]).unwrap();
			resolver.borrow_mut().take().unwrap().fulfill(&"done".into()).unwrap();
			assert_eq!(waiting.await.unwrap(), "done".into());
			assert_eq!(heard.get(), 1);

			let failures = listed(&host);
			assert!(
				failures
					.iter()
					.all(|(operation, _)| operation == "channel.close" || operation == "host.action"),
				"{failures:?}"
			);
			let lost = failures
				.iter()
				.filter(|(_, message)| message.contains("the channel did not close"));
			assert_eq!(lost.count(), 1, "{failures:?}");
			closes_clean(&host).await;
			assert_eq!(listed(&host), []);
		})
		.await;
}

/// A session whose channel fails to close before the Host closes has told its
/// own observers. The Host lists the failure and closes clean.
#[tokio::test(start_paused = true)]
async fn a_channel_that_failed_to_close_fails_no_later_host_close() {
	LocalSet::new()
		.run_until(async {
			let (host, session) = super::close_deadline::dialed_over(failing_channel());
			let failure = session.close(PendingWork::Cancel).await.unwrap_err();
			assert!(failure.to_string().contains("the channel did not close"), "{failure}");
			let failures = listed(&host);
			assert_eq!(failures.len(), 1, "{failures:?}");
			assert_eq!(failures[0].0, "channel.close");
			closes_clean(&host).await;
		})
		.await;
}

/// A Host call that refuses the session's input as malformed ends the session.
/// Its last frames wait for a partner that reads nothing, so the close deadline
/// ends that wait.
#[tokio::test(start_paused = true)]
async fn a_misuse_refusal_waits_for_no_partner_past_the_close_deadline() {
	LocalSet::new()
		.run_until(async {
			let (server, client, ending) = super::lost_write::writing().await;
			let shared = Rc::clone(&ending.accepted.shared);
			let misuse = crate::Error::from_code(sys::ERR_INVALID_ARGUMENT);
			let deadline = Duration::from_millis(sys::HOST_TRANSPORT_CLOSE_MS as u64);
			let refused = tokio::time::timeout(deadline * 2, crate::pump::feed_refused(&shared, misuse.clone()))
				.await
				.expect("the wait outlived the close deadline")
				.unwrap_err();
			assert_eq!(refused.code(), misuse.code(), "{refused:?}");
			let later: Vec<_> = refused.secondary_errors().iter().map(crate::Error::code).collect();
			assert!(later.contains(&sys::ERR_TIMEOUT), "{refused:?}");
			assert_eq!(ending.accepted.closed().await.unwrap_err(), refused);
			server.close(PendingWork::Cancel).await.unwrap();
			client.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// The Host refuses to retire a session. Its release frees that session too, so
/// the refusal is listed and the close still releases everything.
#[tokio::test(start_paused = true)]
async fn a_session_the_host_refuses_to_retire_stops_no_host_close() {
	LocalSet::new()
		.run_until(async {
			let (stream, _partner) = tokio::io::duplex(1 << 16);
			let (host, session) = super::close_deadline::dialed_over(crate::Channel::stream(stream));
			// The C ABI refuses every report about a null session.
			session.shared.ptr.set(core::ptr::null_mut());
			session.shared.close_transport();
			closes_clean(&host).await;
			let failures = listed(&host);
			assert!(
				matches!(&failures[..], [(operation, _)] if operation == "host.release"),
				"{failures:?}"
			);
			let held = Rc::downgrade(&host.shared());
			drop((session, host));
			assert!(held.upgrade().is_none(), "the refused session keeps its Host alive");
		})
		.await;
}

#[test]
fn a_refused_take_has_two_answers_that_do_not_apply_to_a_feed() {
	use sys::PumpRefusal::{Ended, Memory, Misuse, Recheck};
	for (code, feed, take) in [
		(sys::ERR_INTERNAL, Memory, Memory),
		(sys::ERR_NULL_POINTER, Misuse, Misuse),
		(sys::ERR_INVALID_ARGUMENT, Misuse, Misuse),
		(sys::ERR_BUFFER_TOO_SMALL, Ended, Misuse),
		(sys::ERR_CLOSED, Ended, Recheck),
		(sys::ERR_SESSION, Ended, Ended),
		(i32::MIN, Ended, Ended),
	] {
		assert_eq!(sys::pump_refusal(code, false), feed);
		assert_eq!(sys::pump_refusal(code, true), take);
	}
}
