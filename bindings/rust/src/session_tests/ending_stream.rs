//! An in-memory stream that gives the partner's last bytes in one read. Most
//! arms end the stream there, so the reader meets the end before any other
//! task runs.
use super::support::*;

/// What the stream does once a test arms it.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum End {
	/// Not armed. Reads and writes pass through.
	Open,
	/// The partner reads and keeps its stream open after the last bytes.
	Together,
	/// As `Together`, and the partner stopped reading. Every write waits from
	/// the arming on.
	Unread,
	/// The partner still reads, as after a half close.
	Reading,
	/// As `Reading`, but every write waits from the arming on.
	Stalled,
	/// As `Stalled`, and the read after the last bytes fails.
	Broken,
	/// The transport takes every write and finishes no flush after the end.
	Unflushed,
	/// The partner is gone. Every write after the end fails.
	Gone,
}

/// Once `end` is armed, it collects what the partner sends through `last`,
/// gives it in one read, and then does what the arm says.
struct EndingStream {
	inner: tokio::io::DuplexStream,
	last: &'static str,
	end: Rc<Cell<End>>,
	dropped: Rc<Cell<bool>>,
	waiting: Rc<Cell<Option<std::task::Waker>>>,
	collected: Vec<u8>,
	given: bool,
}

/// Sessions of two Hosts, where the accepted side's stream can end.
pub(super) struct Ending {
	pub(super) dialed: Rc<Session>,
	pub(super) accepted: Session,
	pub(super) end: Rc<Cell<End>>,
	pub(super) dropped: Rc<Cell<bool>>,
	waiting: Rc<Cell<Option<std::task::Waker>>>,
}

impl Ending {
	/// The partner of an `Unread` stream reads again.
	pub(super) fn read_again(&self) {
		self.end.set(End::Together);
		if let Some(write) = self.waiting.take() {
			write.wake();
		}
	}
}

/// Connect `client` to `server` over a stream that ends after `last`.
pub(super) async fn connect_ending(client: &Host, server: &Host, last: &'static str) -> Ending {
	let locator = crate::Locator::bare(crate::abi_constants::TRANSPORT_TCP, "127.0.0.1:9016");
	server.set_advertised_locator(&locator).unwrap();
	let (left, inner) = tokio::io::duplex(1 << 16);
	let end = Rc::new(Cell::new(End::Open));
	let dropped = Rc::new(Cell::new(false));
	let waiting = Rc::new(Cell::new(None));
	let stream = EndingStream {
		inner,
		last,
		end: Rc::clone(&end),
		dropped: Rc::clone(&dropped),
		waiting: Rc::clone(&waiting),
		collected: Vec::new(),
		given: false,
	};
	let budget = Some(Duration::from_secs(5));
	let (dialed, accepted) = tokio::join!(
		Session::dial_over(client, &locator, left, budget),
		Session::accept_over(server, "tcp", "127.0.0.1:9016", "127.0.0.1:9016", stream, budget)
	);
	Ending {
		dialed: Rc::new(dialed.unwrap()),
		accepted: accepted.unwrap(),
		end,
		dropped,
		waiting,
	}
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
		if self.given {
			return match self.end.get() {
				End::Together | End::Unread => std::pin::Pin::new(&mut self.inner).poll_read(cx, buf),
				End::Broken => std::task::Poll::Ready(Err(std::io::ErrorKind::ConnectionReset.into())),
				_ => std::task::Poll::Ready(Ok(())),
			};
		}
		if self.end.get() == End::Open {
			return std::pin::Pin::new(&mut self.inner).poll_read(cx, buf);
		}
		while !self
			.collected
			.windows(self.last.len())
			.any(|window| window == self.last.as_bytes())
		{
			let mut bytes = [0; 1024];
			let mut part = tokio::io::ReadBuf::new(&mut bytes);
			std::task::ready!(std::pin::Pin::new(&mut self.inner).poll_read(cx, &mut part))?;
			assert!(!part.filled().is_empty(), "the partner ended its stream first");
			self.collected.extend_from_slice(part.filled());
		}
		buf.put_slice(&self.collected);
		self.given = true;
		std::task::Poll::Ready(Ok(()))
	}
}

impl AsyncWrite for EndingStream {
	fn poll_write(
		mut self: std::pin::Pin<&mut Self>,
		cx: &mut std::task::Context<'_>,
		src: &[u8],
	) -> std::task::Poll<std::io::Result<usize>> {
		match self.end.get() {
			End::Unread | End::Stalled | End::Broken => {
				self.waiting.set(Some(cx.waker().clone()));
				return std::task::Poll::Pending;
			}
			End::Gone if self.given => {
				return std::task::Poll::Ready(Err(std::io::Error::new(
					std::io::ErrorKind::BrokenPipe,
					"the partner is gone",
				)));
			}
			End::Open | End::Together | End::Reading | End::Unflushed | End::Gone => {}
		}
		std::pin::Pin::new(&mut self.inner).poll_write(cx, src)
	}

	fn poll_flush(
		mut self: std::pin::Pin<&mut Self>,
		cx: &mut std::task::Context<'_>,
	) -> std::task::Poll<std::io::Result<()>> {
		if self.given && self.end.get() == End::Unflushed {
			return std::task::Poll::Pending;
		}
		std::pin::Pin::new(&mut self.inner).poll_flush(cx)
	}

	fn poll_shutdown(
		mut self: std::pin::Pin<&mut Self>,
		cx: &mut std::task::Context<'_>,
	) -> std::task::Poll<std::io::Result<()>> {
		std::pin::Pin::new(&mut self.inner).poll_shutdown(cx)
	}
}
