//! What a session does when the Host has no memory for the frame its writer
//! asks for. Only a sealed session allocates in that take.
use std::sync::Arc;

use super::session_end::Short;
use super::support::*;
use crate::{Argument, HostOptions, PendingWork};

/// A Host reachable by its sealed designator, and the count of allocations it
/// has left.
fn sealed_host() -> (Host, crate::Locator, Arc<AtomicUsize>) {
	let left = Arc::new(AtomicUsize::new(usize::MAX));
	let context = crate::Context::with_allocator(Box::new(Short(Arc::clone(&left)))).unwrap();
	let host = Host::new_in(&context, HostOptions::default()).unwrap();
	let locator = crate::Locator::bare(crate::TRANSPORT_NOISE_TCP, &host.sealed_designator().unwrap());
	host.set_advertised_locator(&locator).unwrap();
	(host, locator, left)
}

async fn accept(server: &Host, locator: &crate::Locator, stream: tokio::io::DuplexStream) -> crate::Result<Session> {
	let (reader, writer) = tokio::io::split(stream);
	let transport = crate::session::AcceptedTransport {
		transport: crate::TRANSPORT_NOISE_TCP,
		designator: crate::session::ChannelDesignator::Key(&locator.designator),
		local_address: "127.0.0.1:9017",
		verified_channel_key: None,
	};
	let channel = crate::Channel::byte_stream(reader, writer, Nothing);
	Session::accept_channel(server, transport, channel, Some(Duration::from_secs(5))).await
}

struct Nothing;

impl crate::ChannelClose for Nothing {
	fn poll_close(&mut self, _cx: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
		std::task::Poll::Ready(Ok(()))
	}
}

/// Run the writer's next pass with no memory for the Host. Returns whether the
/// pass is still waiting for memory.
async fn starved_pass(session: &Session, left: &AtomicUsize) -> bool {
	left.store(0, Ordering::Relaxed);
	let covering = crate::pump::writer::request_flush(&session.shared).unwrap();
	// The caller sees a pass that ended the session.
	let pass = tokio::time::timeout(
		Duration::from_millis(1),
		crate::pump::writer::written(&session.shared, covering),
	)
	.await;
	left.store(usize::MAX, Ordering::Relaxed);
	pass.is_err()
}

/// A drain can reach the deadline before the next periodic retry. The
/// writer is asleep inside its current pass when the final FLUSH arrives.
#[tokio::test(start_paused = true)]
async fn the_final_flush_wakes_a_sealed_writer_before_closing() {
	LocalSet::new()
		.run_until(async {
			let (client, _, left) = sealed_host();
			let (server, locator, _) = sealed_host();
			server.publish("sink", || Box::new(|_, _| Ok(Argument::Void))).unwrap();
			let (near, far) = tokio::io::duplex(1 << 16);
			let (dialed, accepted) = tokio::join!(
				Session::dial_over(&client, &locator, near, Some(Duration::from_secs(5))),
				accept(&server, &locator, far)
			);
			let (dialed, accepted) = (dialed.unwrap(), accepted.unwrap());
			let sink = dialed.fetch("sink").await.unwrap();
			tokio::time::sleep(Duration::from_secs(1)).await;
			dialed.tell(&sink, "last", &[]).unwrap();
			super::memory_wait::limit_to_current_use(&client);
			client.set_memory_patience(Duration::from_millis(10)).unwrap();
			assert!(starved_pass(&dialed, &left).await);
			let shared = client.shared();
			shared.drive().await;
			assert_eq!(client.memory_standing().unwrap().sessions_held, 1);
			tokio::time::advance(Duration::from_millis(11)).await;
			shared.drive().await;
			shared.drive().await;
			let after = client.memory_standing().unwrap();
			assert_eq!(after.sessions_ended, 0, "{after:?}");
			assert_eq!(after.sessions_held, 0, "{after:?}");
			client.set_memory_limit(None).unwrap();
			dialed.fetch("sink").await.unwrap();
			drop(accepted);
			client.close(PendingWork::Cancel).await.unwrap();
			server.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// A frame the Host had no memory to seal stays queued, and the session
/// lives. The writer takes it again, so a close after it ends clean.
#[tokio::test(start_paused = true)]
async fn a_frame_without_memory_to_seal_is_taken_again() {
	LocalSet::new()
		.run_until(async {
			for pending in [PendingWork::Finish { grace: None }, PendingWork::Cancel] {
				let (client, _, left) = sealed_host();
				let (server, locator, _) = sealed_host();
				server
					.publish("sink", || Box::new(|_, _| Ok("taken".to_string().into())))
					.unwrap();
				let (near, far) = tokio::io::duplex(1 << 16);
				let (dialed, accepted) = tokio::join!(
					Session::dial_over(&client, &locator, near, Some(Duration::from_secs(5))),
					accept(&server, &locator, far)
				);
				let (dialed, accepted) = (dialed.unwrap(), accepted.unwrap());
				let sink = dialed.fetch("sink").await.unwrap();
				tokio::time::sleep(Duration::from_secs(1)).await;

				// The drain that would flush the frame waits, so the pass below
				// is the first to ask for it.
				let shared = client.shared();
				shared.kicks.starved.set(true);
				dialed.tell(&sink, "last", &[]).unwrap();
				starved_pass(&dialed, &left).await;
				shared.kicks.starved.set(false);
				assert_eq!(dialed.shared.terminal_result(), Ok(()), "the session is alive");
				assert!(!dialed.shared.released.get());

				// A call behind the kept frame is served once the take is made again.
				tokio::time::timeout(Duration::from_secs(8), dialed.fetch("sink"))
					.await
					.expect("the kept frame was never taken again")
					.unwrap();
				assert_eq!(dialed.close(pending).await, Ok(()));
				drop(accepted);
				client.close(PendingWork::Cancel).await.unwrap();
				server.close(PendingWork::Cancel).await.unwrap();
			}
		})
		.await;
}

/// The `op:abort` that ends a FINISH is not output the session owes. When it
/// cannot be sealed it is lost, the next take finds nothing, and the close
/// ends clean at the Host's next tick.
#[tokio::test(start_paused = true)]
async fn a_finish_ends_when_its_abort_cannot_be_sealed() {
	LocalSet::new()
		.run_until(async {
			let (client, _, left) = sealed_host();
			let (server, locator, _) = sealed_host();
			let (near, far) = tokio::io::duplex(1 << 16);
			let (dialed, accepted) = tokio::join!(
				Session::dial_over(&client, &locator, near, Some(Duration::from_secs(5))),
				accept(&server, &locator, far)
			);
			let (dialed, accepted) = (dialed.unwrap(), accepted.unwrap());
			tokio::time::sleep(Duration::from_secs(1)).await;

			let shared = client.shared();
			shared.kicks.starved.set(true);
			let mut closing = std::pin::pin!(dialed.close(PendingWork::Finish { grace: None }));
			std::future::poll_fn(|cx| {
				assert!(std::future::Future::poll(closing.as_mut(), cx).is_pending());
				std::task::Poll::Ready(())
			})
			.await;
			// The Host queues the abort in this drain, which runs before the
			// writer can, so the pass below is the first to ask for it.
			shared.kicks.starved.set(false);
			shared.drain().await.unwrap();
			let started = tokio::time::Instant::now();
			assert!(starved_pass(&dialed, &left).await, "the pass asked for no abort");
			assert_eq!(closing.await, Ok(()));
			assert_eq!(dialed.closed().await, Ok(()));
			let interval = Duration::from_millis(sys::HOST_MEMORY_RETRY_MS as u64);
			assert!(started.elapsed() <= interval * 2, "{:?}", started.elapsed());
			client.close(PendingWork::Cancel).await.unwrap();
			drop(accepted);
			server.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// A handshake message the Host had no memory for is still queued, so the
/// session lives and its writer takes the message again.
#[tokio::test(start_paused = true)]
async fn a_handshake_message_without_memory_is_taken_again() {
	LocalSet::new()
		.run_until(async {
			let (client, _, left) = sealed_host();
			let (server, locator, _) = sealed_host();
			let (near, far) = tokio::io::duplex(1 << 16);
			let owned = crate::uri::OwnedLocator::new(&locator).unwrap();
			let mut ptr = core::ptr::null_mut();
			// SAFETY: the Host, owned locator and out slot stay live through the call.
			// SessionShared takes ownership of the returned session below.
			crate::host::check_host(unsafe {
				ffi::glowcap_host_session_open_dialed_locator(
					client.shared().raw(),
					owned.borrow_view().unwrap(),
					&mut ptr,
				)
			})
			.unwrap();
			let dialed = Session::owning(SessionShared::new(ptr, client.shared(), near));
			starved_pass(&dialed, &left).await;
			assert_eq!(dialed.shared.terminal_result(), Ok(()), "the session is alive");
			assert!(!dialed.shared.released.get());

			let (opened, accepted) = tokio::join!(
				crate::pump::run_handshake(&dialed.shared, false),
				accept(&server, &locator, far)
			);
			opened.unwrap();
			drop(accepted.unwrap());
			drop(dialed);
			client.close(PendingWork::Cancel).await.unwrap();
			server.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}
