//! The pressure abort leaves through the final flush, then a TCP stream
//! shuts down writes and retires its existing reader under one deadline.
use super::support::*;
use crate::{Argument, PendingWork};
use std::{
	io,
	pin::Pin,
	task::{Context, Poll},
};
use tokio::io::{AsyncWriteExt, ReadBuf};

#[derive(Default)]
struct Observation {
	shutdown: Cell<bool>,
	shutdown_at: Cell<Option<tokio::time::Instant>>,
	shutdown_ready: tokio::sync::Notify,
	flushed: Cell<bool>,
	eof: Cell<bool>,
	keep_reading: Cell<bool>,
}
struct Stream {
	inner: tokio::net::TcpStream,
	seen: Rc<Observation>,
}
impl AsyncRead for Stream {
	fn poll_read(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut ReadBuf<'_>) -> Poll<io::Result<()>> {
		if self.seen.shutdown.get() && self.seen.keep_reading.get() {
			// Deliberately avoid Tokio's cooperative budget: the close driver
			// must yield and enforce its deadline even for always-ready input.
			buf.put_slice(&[0]);
			return Poll::Ready(Ok(()));
		}
		let before = buf.filled().len();
		let polled = Pin::new(&mut self.inner).poll_read(cx, buf);
		if self.seen.shutdown.get() && matches!(polled, Poll::Ready(Ok(()))) && buf.filled().len() == before {
			self.seen.eof.set(true);
		}
		polled
	}
}
impl AsyncWrite for Stream {
	fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context<'_>, bytes: &[u8]) -> Poll<io::Result<usize>> {
		assert!(!self.seen.shutdown.get(), "write after shutdown");
		self.seen.flushed.set(false);
		Pin::new(&mut self.inner).poll_write(cx, bytes)
	}
	fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
		let polled = Pin::new(&mut self.inner).poll_flush(cx);
		if matches!(polled, Poll::Ready(Ok(()))) {
			self.seen.flushed.set(true);
		}
		polled
	}
	fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
		assert!(self.seen.flushed.get(), "shutdown before the last flush");
		if !self.seen.shutdown.replace(true) {
			self.seen.shutdown_at.set(Some(tokio::time::Instant::now()));
			self.seen.shutdown_ready.notify_one();
		}
		Pin::new(&mut self.inner).poll_shutdown(cx)
	}
}

async fn pair(keep_reading: bool) -> (Host, Host, Session, Session, Rc<Observation>) {
	let server = Host::new_host();
	let client = Host::new_host();
	server
		.publish("pressure", || Box::new(|_, _| Ok(Argument::Void)))
		.unwrap();
	let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
	let address = listener.local_addr().unwrap();
	let local = address.to_string();
	let locator = crate::Locator::bare(crate::TRANSPORT_TCP, &local);
	server.set_advertised_locator(&locator).unwrap();
	let (left, accepted) = tokio::join!(tokio::net::TcpStream::connect(address), listener.accept());
	let left = left.unwrap();
	let (inner, _) = accepted.unwrap();
	let seen = Rc::new(Observation::default());
	seen.keep_reading.set(keep_reading);
	let right = Stream {
		inner,
		seen: Rc::clone(&seen),
	};
	let budget = Some(Duration::from_secs(5));
	let (dialed, accepted) = tokio::join!(
		Session::dial_over(&client, &locator, left, budget),
		Session::accept_over(
			&server,
			crate::TRANSPORT_TCP,
			&locator.designator,
			&local,
			right,
			budget
		)
	);
	(server, client, dialed.unwrap(), accepted.unwrap(), seen)
}

async fn pressure_close(keep_reading: bool) {
	LocalSet::new()
		.run_until(async {
			let (server, client, dialed, accepted, seen) = pair(keep_reading).await;

			super::memory_wait::limit_to_current_use(&server);
			let patience = Duration::from_millis(20);
			server.set_memory_patience(patience).unwrap();
			let asking = tokio::task::spawn_local(async move { dialed.fetch("pressure").await });
			// Let real TCP readiness deliver the request before pausing time.
			// Advancing a paused clock while waiting for OS readiness measures
			// scheduling of the test's network, rather than the close budget.
			tokio::time::timeout(Duration::from_secs(3), async {
				while server.memory_standing().unwrap().sessions_held == 0 {
					tokio::task::yield_now().await;
				}
			})
			.await
			.expect("the request never reached memory admission");
			tokio::time::pause();
			let close = Duration::from_millis(sys::HOST_TRANSPORT_CLOSE_MS as u64);
			// Explicitly advance paused time even when the supplied read half
			// keeps returning bytes and never lets Tokio auto-advance.
			let clock_seen = Rc::clone(&seen);
			let clock = tokio::task::spawn_local(async move {
				clock_seen.shutdown_ready.notified().await;
				loop {
					tokio::task::yield_now().await;
					tokio::time::advance(Duration::from_millis(1)).await;
				}
			});
			let result = tokio::time::timeout(close * 3 + patience, async { tokio::join!(accepted.closed(), asking) })
				.await
				.expect("pressure close outlived its deadline");
			clock.abort();
			let error = result.0.expect_err("pressure ended cleanly");
			assert!(error.abort().is_some(), "{error}");
			assert!(result.1.unwrap().is_err());
			assert!(seen.shutdown.get(), "the final pressure flush did not shut down writes");
			assert_eq!(seen.eof.get(), !keep_reading);
			if keep_reading {
				let elapsed = seen.shutdown_at.get().unwrap().elapsed();
				assert!(elapsed >= close - Duration::from_millis(1), "{elapsed:?}");
				assert!(elapsed <= close + Duration::from_millis(1), "{elapsed:?}");
			}
			server.close(PendingWork::Cancel).await.unwrap();
			client.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}

#[tokio::test]
async fn a_pressure_abort_shuts_writes_and_drains_the_existing_tcp_reader() {
	pressure_close(false).await;
}

#[tokio::test]
async fn an_always_ready_reader_cannot_starve_the_pressure_close_deadline() {
	pressure_close(true).await;
}

#[tokio::test]
async fn ordinary_close_does_not_add_a_write_shutdown_or_read_wait() {
	LocalSet::new()
		.run_until(async {
			let (server, client, _dialed, accepted, seen) = pair(true).await;
			accepted.close(PendingWork::Cancel).await.unwrap();
			assert!(!seen.shutdown.get());
			server.close(PendingWork::Cancel).await.unwrap();
			client.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}

async fn expect_pending(mut task: Pin<&mut impl Future>) {
	std::future::poll_fn(|cx| {
		assert!(task.as_mut().poll(cx).is_pending());
		Poll::Ready(())
	})
	.await;
}

#[tokio::test(start_paused = true)]
async fn a_flushed_abort_reclaims_a_parked_reader_without_peer_traffic() {
	LocalSet::new()
		.run_until(async {
			let (stream, mut peer) = tokio::io::duplex(64 * 1024);
			let channel = crate::Channel::stream(stream).for_transport(crate::TRANSPORT_TCP);
			let (host, session) = super::close_deadline::dialed_over(channel);
			let shared = &session.shared;
			let wire = shared.pump().unwrap();
			let mut reader = std::pin::pin!(crate::pump::serve_loop(Rc::clone(shared)));
			let mut retired = std::pin::pin!(session.closed());
			expect_pending(reader.as_mut()).await;
			expect_pending(retired.as_mut()).await;
			assert!(wire.reader.borrow().is_none());

			// Enter the same handoff as the writer after its final flush.
			// The peer stays silent until the serving task gives up the reader.
			shared.record_close_result(sys::OK);
			let mut closing = std::pin::pin!(crate::pump::pressure_close::finish(shared, wire));
			expect_pending(closing.as_mut()).await;
			tokio::time::timeout(Duration::ZERO, reader)
				.await
				.expect("the reader still needs a packet after the final flush")
				.unwrap();
			expect_pending(retired.as_mut()).await;
			peer.shutdown().await.unwrap();
			closing.await.unwrap();
			shared.close_transport();
			retired.await.unwrap();
			host.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}

#[tokio::test(start_paused = true)]
async fn cancelling_read_retirement_closes_the_transport() {
	LocalSet::new()
		.run_until(async {
			let (stream, mut peer) = tokio::io::duplex(64);
			let channel = crate::Channel::stream(stream).for_transport(crate::TRANSPORT_TCP);
			let (host, session) = super::close_deadline::dialed_over(channel);
			let shared = &session.shared;
			let wire = shared.pump().unwrap();
			{
				let closing = std::pin::pin!(crate::pump::pressure_close::finish(shared, wire));
				expect_pending(closing).await;
			}
			assert!(
				wire.retiring.get(),
				"a cancelled drain left its half-closed transport live"
			);
			peer.shutdown().await.unwrap();
			drop(session);
			host.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}
