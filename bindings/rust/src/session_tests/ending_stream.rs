//! An in-memory stream that gives the partner's last bytes in one read. Most
//! arms end the stream there, so the reader meets the end before any other
//! task runs.
use std::cell::RefCell;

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
	/// As `Together`, and the read after the last bytes fails.
	Severed,
	/// Every read and every write fails after the last bytes.
	Cut,
	/// The transport takes every write and finishes no flush after the end.
	Unflushed,
	/// As `Together`, but the transport keeps every write in its buffer and
	/// finishes no flush.
	Buffered,
	/// As `Buffered`, and the read after the last bytes fails.
	Reset,
	/// The partner is gone. Every write after the end fails.
	Gone,
	/// As `Together`, but every write after the last bytes fails.
	Unwritable,
}

/// Once `end` is armed, it collects what the partner sends through `last`,
/// gives it in one read, and then does what the arm says.
struct EndingStream {
	inner: tokio::io::DuplexStream,
	last: &'static str,
	end: Rc<Cell<End>>,
	dropped: Rc<Cell<bool>>,
	stalled: Rc<Cell<bool>>,
	waiting: Rc<RefCell<Vec<std::task::Waker>>>,
	collected: Vec<u8>,
	given: bool,
	/// What `Buffered` and `Reset` took, sent by the first flush that finishes.
	unsent: Vec<u8>,
}

/// The channel's close, which has nothing to wait for. A session reports its
/// channel gone when this close starts and releases its handle once it ends.
pub(super) struct EndingClose;

impl crate::ChannelClose for EndingClose {
	fn poll_close(&mut self, _cx: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
		std::task::Poll::Ready(Ok(()))
	}
}

/// Sessions of two Hosts, where the accepted side's stream can end.
pub(super) struct Ending {
	pub(super) dialed: Rc<Session>,
	pub(super) accepted: Session,
	pub(super) end: Rc<Cell<End>>,
	pub(super) dropped: Rc<Cell<bool>>,
	/// Whether a write waits, or a flush under `Buffered` or `Reset`, which means
	/// the session took a frame that the transport has not sent.
	pub(super) stalled: Rc<Cell<bool>>,
	waiting: Rc<RefCell<Vec<std::task::Waker>>>,
}

impl Ending {
	/// Change the arm and wake the reads and writes waiting under the last one.
	pub(super) fn turn(&self, end: End) {
		self.end.set(end);
		for waiting in self.waiting.take() {
			waiting.wake();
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
	let stalled = Rc::new(Cell::new(false));
	let waiting = Rc::new(RefCell::new(Vec::new()));
	let stream = EndingStream {
		inner,
		last,
		end: Rc::clone(&end),
		dropped: Rc::clone(&dropped),
		stalled: Rc::clone(&stalled),
		waiting: Rc::clone(&waiting),
		collected: Vec::new(),
		given: false,
		unsent: Vec::new(),
	};
	let (reader, writer) = tokio::io::split(stream);
	let channel = crate::Channel::byte_stream(reader, writer, EndingClose);
	let transport = crate::session::AcceptedTransport {
		transport: "tcp",
		designator: crate::session::ChannelDesignator::Address("127.0.0.1:9016"),
		local_address: "127.0.0.1:9016",
		verified_channel_key: None,
	};
	let budget = Some(Duration::from_secs(5));
	let (dialed, accepted) = tokio::join!(
		Session::dial_over(client, &locator, left, budget),
		Session::accept_channel(server, transport, channel, budget)
	);
	Ending {
		dialed: Rc::new(dialed.unwrap()),
		accepted: accepted.unwrap(),
		end,
		dropped,
		stalled,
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
				End::Together | End::Unread | End::Buffered | End::Unwritable => {
					self.waiting.borrow_mut().push(cx.waker().clone());
					std::pin::Pin::new(&mut self.inner).poll_read(cx, buf)
				}
				End::Broken | End::Severed | End::Reset | End::Cut => {
					std::task::Poll::Ready(Err(std::io::ErrorKind::ConnectionReset.into()))
				}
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
		self.stalled.set(false);
		match self.end.get() {
			End::Unread | End::Stalled | End::Broken => {
				self.stalled.set(true);
				self.waiting.borrow_mut().push(cx.waker().clone());
				return std::task::Poll::Pending;
			}
			End::Buffered | End::Reset => {
				self.unsent.extend_from_slice(src);
				return std::task::Poll::Ready(Ok(src.len()));
			}
			End::Gone | End::Unwritable | End::Cut if self.given => {
				return std::task::Poll::Ready(Err(std::io::Error::new(
					std::io::ErrorKind::BrokenPipe,
					"the partner is gone",
				)));
			}
			End::Open
			| End::Together
			| End::Severed
			| End::Cut
			| End::Reading
			| End::Unflushed
			| End::Gone
			| End::Unwritable => {}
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
		if matches!(self.end.get(), End::Buffered | End::Reset) {
			self.stalled.set(true);
			self.waiting.borrow_mut().push(cx.waker().clone());
			return std::task::Poll::Pending;
		}
		while !self.unsent.is_empty() {
			let stream = &mut *self;
			let sent = std::task::ready!(std::pin::Pin::new(&mut stream.inner).poll_write(cx, &stream.unsent))?;
			stream.unsent.drain(..sent);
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
