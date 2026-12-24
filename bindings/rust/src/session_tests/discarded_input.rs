//! A stream that ends while the session still holds received input fails its
//! serve loop with the Host's cause, after the teardown has run.
use super::support::*;

/// The last name the partner fetches.
const LAST_NAME: &str = "name-5";

/// An in-memory stream. Once `ending` is set it collects what the partner
/// sends through `LAST_NAME`, gives it in one read, and ends. Its writes wait
/// from then on, so every queued reply stays queued.
struct EndingStream {
	inner: tokio::io::DuplexStream,
	ending: Rc<Cell<bool>>,
	collected: Vec<u8>,
	ended: bool,
	dropped: Rc<Cell<bool>>,
}

impl Drop for EndingStream {
	fn drop(&mut self) {
		self.dropped.set(true);
	}
}

impl AsyncRead for EndingStream {
	fn poll_read(
		mut self: std::pin::Pin<&mut Self>,
		cx: &mut std::task::Context<'_>,
		buf: &mut tokio::io::ReadBuf<'_>,
	) -> std::task::Poll<std::io::Result<()>> {
		if self.ended {
			return std::task::Poll::Ready(Ok(()));
		}
		if !self.ending.get() {
			return std::pin::Pin::new(&mut self.inner).poll_read(cx, buf);
		}
		while !self
			.collected
			.windows(LAST_NAME.len())
			.any(|window| window == LAST_NAME.as_bytes())
		{
			let mut bytes = [0; 1024];
			let mut part = tokio::io::ReadBuf::new(&mut bytes);
			std::task::ready!(std::pin::Pin::new(&mut self.inner).poll_read(cx, &mut part))?;
			assert!(!part.filled().is_empty(), "the partner ended its stream first");
			self.collected.extend_from_slice(part.filled());
		}
		buf.put_slice(&self.collected);
		self.ended = true;
		std::task::Poll::Ready(Ok(()))
	}
}

impl AsyncWrite for EndingStream {
	fn poll_write(
		mut self: std::pin::Pin<&mut Self>,
		cx: &mut std::task::Context<'_>,
		src: &[u8],
	) -> std::task::Poll<std::io::Result<usize>> {
		if self.ending.get() {
			return std::task::Poll::Pending;
		}
		std::pin::Pin::new(&mut self.inner).poll_write(cx, src)
	}

	fn poll_flush(
		mut self: std::pin::Pin<&mut Self>,
		cx: &mut std::task::Context<'_>,
	) -> std::task::Poll<std::io::Result<()>> {
		std::pin::Pin::new(&mut self.inner).poll_flush(cx)
	}

	fn poll_shutdown(
		mut self: std::pin::Pin<&mut Self>,
		cx: &mut std::task::Context<'_>,
	) -> std::task::Poll<std::io::Result<()>> {
		std::pin::Pin::new(&mut self.inner).poll_shutdown(cx)
	}
}

#[tokio::test]
async fn an_end_of_stream_that_discards_received_input_fails_serve_after_teardown() {
	LocalSet::new()
		.run_until(async {
			let server = Host::new_host();
			let client = Host::new_host();
			// Any queued reply is at the high-water mark, so the first fetch
			// answered holds the ones behind it.
			server
				.set_session_limits(crate::SessionLimitOptions {
					outbound_high_water_bytes: 1,
					..Default::default()
				})
				.unwrap();
			let locator = crate::Locator::bare(crate::abi_constants::TRANSPORT_TCP, "127.0.0.1:9016");
			server.set_advertised_locator(&locator).unwrap();
			let (left, right) = tokio::io::duplex(1 << 16);
			let ending = Rc::new(Cell::new(false));
			let dropped = Rc::new(Cell::new(false));
			let stream = EndingStream {
				inner: right,
				ending: Rc::clone(&ending),
				collected: Vec::new(),
				ended: false,
				dropped: Rc::clone(&dropped),
			};
			let budget = Some(Duration::from_secs(5));
			let (dialed, accepted) = tokio::join!(
				Session::dial_over(&client, &locator, left, budget),
				Session::accept_over(&server, "tcp", "127.0.0.1:9016", "127.0.0.1:9016", stream, budget)
			);
			let (dialed, accepted) = (Rc::new(dialed.unwrap()), accepted.unwrap());
			ending.set(true);
			let fetches: Vec<_> = (0..6)
				.map(|index| {
					let dialed = Rc::clone(&dialed);
					tokio::task::spawn_local(async move { dialed.fetch(&format!("name-{index}")).await })
				})
				.collect();

			let failure = tokio::time::timeout(Duration::from_secs(3), accepted.serve())
				.await
				.expect("the discarded input must end the serve loop")
				.unwrap_err();
			assert_eq!(failure.code(), sys::ERR_SESSION, "{failure}");
			assert!(failure.to_string().contains("ReceivedInputDiscarded"), "{failure}");
			// The rest of the teardown ran: later observers see the same
			// cause, and the transport closed.
			assert_eq!(accepted.closed().await.unwrap_err(), failure);
			tokio::time::timeout(Duration::from_secs(3), async {
				while !dropped.get() {
					tokio::task::yield_now().await;
				}
			})
			.await
			.expect("the serve loop left its transport open");

			// The Host retains the session's failure as its own close result.
			let _ = server.close(crate::PendingWork::Cancel).await;
			client.close(crate::PendingWork::Cancel).await.unwrap();
			for fetch in fetches {
				fetch.await.unwrap().unwrap_err();
			}
		})
		.await;
}
