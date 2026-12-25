//! Which failure a session ends with, for each answer the Host gives when the
//! transport ends.
use std::sync::Arc;

use super::ending_stream::{End, Ending, connect_ending};
use super::lost_write::{idle, writing};
use super::support::*;
use crate::{HostOptions, PendingWork};

const LAST: &str = "end-last";
const REPLY: usize = 2048;

/// An allocator with a number of allocations left to give.
pub(super) struct Short(pub(super) Arc<AtomicUsize>);

// SAFETY: `alloc` returns null or a fresh block of the requested layout, valid until `free`.
unsafe impl crate::ContextAllocator for Short {
	fn alloc(&self, size: usize, alignment: usize) -> *mut u8 {
		let take = |left: usize| left.checked_sub(1);
		if self.0.try_update(Ordering::Relaxed, Ordering::Relaxed, take).is_err() {
			return std::ptr::null_mut();
		}
		let layout = std::alloc::Layout::from_size_align(size.max(1), alignment).unwrap();
		// SAFETY: `layout` has a nonzero size and the alignment the C side requested.
		unsafe { std::alloc::alloc(layout) }
	}

	unsafe fn free(&self, ptr: *mut u8, size: usize, alignment: usize) {
		let layout = std::alloc::Layout::from_size_align(size.max(1), alignment).unwrap();
		// SAFETY: `ptr` came from `alloc` above under the same size and alignment.
		unsafe { std::alloc::dealloc(ptr, layout) };
	}
}

/// The session's error, as every observer of its end sees it.
async fn ended(ending: &Ending) -> crate::Result<()> {
	let served = tokio::time::timeout(Duration::from_secs(6), ending.accepted.serve())
		.await
		.expect("the session outlived its close deadline");
	assert_eq!(ending.accepted.closed().await, served);
	served
}

async fn close(server: Host, client: Host) {
	// The Host may retain the failure the test already asserted.
	let _ = server.close(PendingWork::Cancel).await;
	client.close(PendingWork::Cancel).await.unwrap();
}

pub(super) fn consequences(failure: &crate::Error) -> Vec<String> {
	failure.secondary_errors().iter().map(ToString::to_string).collect()
}

#[tokio::test(start_paused = true)]
async fn an_end_that_lost_nothing_is_clean() {
	LocalSet::new()
		.run_until(async {
			let (server, client, ending, _inbox) = idle().await;
			ending.turn(End::Reading);
			ended(&ending).await.unwrap();
			close(server, client).await;
		})
		.await;
}

#[tokio::test(start_paused = true)]
async fn a_failed_read_that_lost_nothing_is_the_whole_error() {
	LocalSet::new()
		.run_until(async {
			let (server, client, ending, _inbox) = idle().await;
			ending.turn(End::Severed);
			let failure = ended(&ending).await.unwrap_err();
			assert_eq!(failure.kind(), ErrorKind::Io, "{failure:?}");
			assert!(consequences(&failure).is_empty(), "{failure:?}");
			close(server, client).await;
		})
		.await;
}

#[tokio::test(start_paused = true)]
async fn a_discard_follows_the_failed_transport() {
	LocalSet::new()
		.run_until(async {
			for (end, cause) in [
				(End::Severed, "connection reset"),
				(End::Unwritable, "the partner is gone"),
			] {
				let (server, client, ending) = writing().await;
				ending.turn(end);
				let failure = ended(&ending).await.unwrap_err();
				assert!(failure.to_string().contains(cause), "{failure:?}");
				let later = consequences(&failure);
				assert!(later[0].contains("QueuedOutputDiscarded"), "{failure:?}");
				close(server, client).await;
			}
		})
		.await;
}

/// The stream ended without failing, so the discard is the session's own error.
#[tokio::test(start_paused = true)]
async fn a_discard_without_a_failed_transport_is_the_error() {
	LocalSet::new()
		.run_until(async {
			let (server, client, ending) = writing().await;
			let shared = &ending.accepted.shared;
			shared.report_transport_closed(sys::TRANSPORT_ENDED, None).unwrap();
			shared.close_transport();
			let failure = ended(&ending).await.unwrap_err();
			assert_eq!(failure.code(), sys::ERR_SESSION, "{failure:?}");
			assert_eq!(failure.abort().unwrap().error_name, "QueuedOutputDiscarded");
			assert!(consequences(&failure).is_empty(), "{failure:?}");
			close(server, client).await;
		})
		.await;
}

/// The report after a refused feed names the failure that feed already raised.
#[tokio::test(start_paused = true)]
async fn a_refused_feed_is_recorded_once() {
	LocalSet::new()
		.run_until(async {
			let (server, client, ending, _inbox) = idle().await;
			let shared = Rc::clone(&ending.accepted.shared);
			// One frame of one byte that no codec accepts.
			let refused = crate::pump::feed(&shared, b"1:\xff").await.unwrap_err();
			let failure = ended(&ending).await.unwrap_err();
			assert_eq!(failure, refused);
			assert!(failure.abort().is_some(), "{failure:?}");
			assert!(consequences(&failure).is_empty(), "{failure:?}");
			close(server, client).await;
		})
		.await;
}

/// How the transport ends after the Host has ended the session.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Then {
	Nothing,
	ReadFails,
	WriteFails,
}

/// The Host ends a session whose held input it has no memory to resume, and no
/// feed is there to refuse. A transport that fails after it only follows.
#[tokio::test(start_paused = true)]
async fn a_session_the_host_ended_reports_the_hosts_failure_first() {
	LocalSet::new()
		.run_until(async {
			for then in [Then::Nothing, Then::ReadFails, Then::WriteFails] {
				let left = Arc::new(AtomicUsize::new(usize::MAX));
				let context = crate::Context::with_allocator(Box::new(Short(Arc::clone(&left)))).unwrap();
				let server = Host::new_in(&context, HostOptions::default()).unwrap();
				let client = Host::new_host();
				server
					.set_session_limits(crate::SessionLimitOptions {
						outbound_high_water_bytes: REPLY / 2,
						..Default::default()
					})
					.unwrap();
				server
					.publish("count", || Box::new(|_, _| Ok("0".repeat(REPLY).into())))
					.unwrap();
				let ending = connect_ending(&client, &server, LAST).await;
				let count = ending.dialed.fetch("count").await.unwrap();
				ending.end.set(End::Unread);
				let calls = ["first", "second", LAST].map(|verb| ending.dialed.send(&count, verb, &[]));
				tokio::time::sleep(Duration::from_secs(1)).await;
				assert!(ending.stalled.get(), "no write waits");
				// The writer's next take makes the room that resumes the held
				// call. The drain that resumes it is run here, so that the
				// transport can fail before its close is carried out.
				server.shared().kicks.starved.set(true);
				ending.turn(End::Together);
				tokio::time::sleep(Duration::from_millis(1)).await;
				server.shared().kicks.starved.set(false);
				left.store(0, Ordering::Relaxed);
				let (actions, _) = crate::action::park(&server.shared());
				left.store(usize::MAX, Ordering::Relaxed);
				server.shared().kicks.planted.borrow_mut().extend(actions);
				match then {
					Then::Nothing => {}
					Then::ReadFails => ending.turn(End::Severed),
					Then::WriteFails => ending.accepted.shared.fail_write(crate::Error::with_detail(
						sys::ERR_INTERNAL,
						"the partner is gone".to_string(),
					)),
				}
				let failure = ended(&ending).await.unwrap_err();
				let abort = failure.abort().expect("the Host's failure");
				assert!(abort.error_name.ends_with("OutOfMemory"), "{then:?}: {failure:?}");
				let followed = consequences(&failure);
				match then {
					Then::Nothing => assert!(followed.is_empty(), "{failure:?}"),
					Then::ReadFails => assert!(followed[0].contains("connection reset"), "{failure:?}"),
					Then::WriteFails => assert!(followed[0].contains("the partner is gone"), "{failure:?}"),
				}
				drop(calls);
				close(server, client).await;
			}
		})
		.await;
}

fn assert_truncated(failure: &crate::Error) {
	assert_eq!(failure.code(), sys::ERR_SESSION, "{failure:?}");
	assert_eq!(
		failure.abort().expect("the Host's failure").error_name,
		"TruncatedFrame"
	);
	assert!(consequences(failure).is_empty(), "{failure:?}");
}

#[tokio::test(start_paused = true)]
async fn a_stream_cut_inside_a_frame_fails_an_open_session() {
	LocalSet::new()
		.run_until(async {
			let (server, client, ending, _inbox) = idle().await;
			crate::pump::feed(&ending.accepted.shared, b"9:ab").await.unwrap();
			ending.turn(End::Reading);
			assert_truncated(&ended(&ending).await.unwrap_err());
			close(server, client).await;
		})
		.await;
}

#[tokio::test(start_paused = true)]
async fn a_stream_cut_inside_the_hello_fails_the_opener() {
	use tokio::io::AsyncWriteExt;
	LocalSet::new()
		.run_until(async {
			let host = Host::new_host();
			let locator = crate::Locator::bare(crate::abi_constants::TRANSPORT_TCP, "127.0.0.1:9016");
			for (sent, truncated) in [("9:ab", true), ("", false)] {
				let (stream, mut partner) = tokio::io::duplex(1 << 16);
				partner.write_all(sent.as_bytes()).await.unwrap();
				partner.shutdown().await.unwrap();
				let opening = Session::dial_over(&host, &locator, stream, Some(Duration::from_secs(5)));
				let failure = opening.await.err().expect("the hello never came");
				if truncated {
					assert_truncated(&failure);
				} else {
					assert_eq!(failure.code(), sys::ERR_CLOSED, "{failure:?}");
				}
			}
			host.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// This side closes while a frame is still arriving, which cuts nothing and
/// abandons what it had not written.
#[tokio::test(start_paused = true)]
async fn a_close_from_this_side_reads_no_arriving_frame_as_cut() {
	LocalSet::new()
		.run_until(async {
			for way in ["close", "drop", "transport", "writing", "callback", "host"] {
				let (server, client, ending) = if way == "writing" {
					writing().await
				} else {
					let (server, client, ending, _inbox) = idle().await;
					(server, client, ending)
				};
				let shared = Rc::clone(&ending.accepted.shared);
				crate::pump::feed(&shared, b"9:ab").await.unwrap();
				let Ending { accepted, dialed, .. } = ending;
				let observer = accepted.borrowed();
				match way {
					"close" => accepted.close(PendingWork::Cancel).await.unwrap(),
					"drop" => drop(accepted),
					"transport" | "writing" => shared.close_transport(),
					"callback" => {
						let callback = crate::trampoline::CallbackGuard::enter();
						shared.close_transport();
						let channel = shared.pump().unwrap();
						assert!(!channel.close_reported.get(), "a callback releases no session");
						drop(callback);
						tokio::time::sleep(Duration::from_secs(1)).await;
						assert!(shared.released.get(), "the release waits for no caller");
					}
					_ => server.close(PendingWork::Cancel).await.unwrap(),
				}
				let closed = tokio::time::timeout(Duration::from_secs(6), observer.closed()).await;
				assert_eq!(closed.expect(way), Ok(()), "{way}");
				drop(dialed);
				close(server, client).await;
			}
		})
		.await;
}

/// Giving up a handshake cuts nothing either, however much of the hello came.
#[tokio::test(start_paused = true)]
async fn a_handshake_this_side_gives_up_reads_no_arriving_hello_as_cut() {
	use tokio::io::AsyncWriteExt;
	LocalSet::new()
		.run_until(async {
			for cancelled in [false, true] {
				let host = Host::new_host();
				let locator = crate::Locator::bare(crate::abi_constants::TRANSPORT_TCP, "127.0.0.1:9016");
				let (stream, mut partner) = tokio::io::duplex(1 << 16);
				partner.write_all(b"9:ab").await.unwrap();
				let opening = Session::dial_over(&host, &locator, stream, Some(Duration::from_secs(5)));
				if cancelled {
					let mut opening = Box::pin(opening);
					let waited = tokio::time::timeout(Duration::from_secs(1), &mut opening).await;
					assert!(waited.is_err(), "the hello never came");
					let shared = Rc::clone(host.shared().sessions.borrow().values().next().unwrap());
					drop(opening);
					assert_eq!(Session::view(shared).closed().await, Ok(()));
				} else {
					let failure = opening.await.err().expect("the hello never came");
					assert_eq!(failure.code(), sys::ERR_TIMEOUT, "{failure:?}");
					assert!(consequences(&failure).is_empty(), "{failure:?}");
				}
				host.close(PendingWork::Cancel).await.unwrap();
			}
		})
		.await;
}

/// A finish asked for before the partner ended its stream inside a frame owes
/// only its output, so the partial frame counts for nothing.
#[tokio::test(start_paused = true)]
async fn a_stream_cut_under_a_finish_costs_only_the_output() {
	LocalSet::new()
		.run_until(async {
			for owed in [false, true] {
				let (server, client, ending) = if owed {
					writing().await
				} else {
					let (server, client, ending, _inbox) = idle().await;
					(server, client, ending)
				};
				let shared = &ending.accepted.shared;
				crate::pump::feed(shared, b"9:ab").await.unwrap();
				let mut closing = std::pin::pin!(ending.accepted.close(PendingWork::Finish { grace: None }));
				std::future::poll_fn(|cx| {
					assert!(std::future::Future::poll(closing.as_mut(), cx).is_pending());
					std::task::Poll::Ready(())
				})
				.await;
				shared.report_transport_closed(sys::TRANSPORT_ENDED, None).unwrap();
				shared.close_transport();
				let closed = closing.await;
				if owed {
					let failure = closed.unwrap_err();
					assert_eq!(failure.abort().unwrap().error_name, "QueuedOutputDiscarded");
					assert!(consequences(&failure).is_empty(), "{failure:?}");
				} else {
					assert_eq!(closed, Ok(()));
				}
				close(server, client).await;
			}
		})
		.await;
}

/// A finish never lets go of output it still owes, so its deadline is a failed
/// write that names what was lost.
#[tokio::test(start_paused = true)]
async fn a_finish_that_misses_its_deadline_names_the_lost_output() {
	LocalSet::new()
		.run_until(async {
			let (server, client, ending) = writing().await;
			let closing = ending.accepted.close(PendingWork::Finish { grace: None });
			let failure = closing.await.unwrap_err();
			assert_eq!(failure.code(), sys::ERR_TIMEOUT, "{failure:?}");
			assert!(
				consequences(&failure)[0].contains("QueuedOutputDiscarded"),
				"{failure:?}"
			);
			close(server, client).await;
		})
		.await;
}
