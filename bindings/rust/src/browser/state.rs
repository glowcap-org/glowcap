//! What a browser channel has received and how it ended, apart from its socket.
use std::{collections::VecDeque, io, task::Waker};

#[derive(Clone)]
pub(super) struct Failure(pub(super) io::ErrorKind, pub(super) String);
impl Failure {
	pub(super) fn error(&self) -> io::Error {
		io::Error::new(self.0, self.1.clone())
	}
}

/// Where the channel stands between open and retired. `Unretired` is a close
/// that failed: the socket refused it, or it outlived the deadline. Only that
/// answers a close.
#[derive(Default)]
enum Phase {
	#[default]
	Open,
	/// A close was requested, and the socket's own close event is awaited.
	Closing,
	Closed,
	Unretired(Failure),
}

#[derive(Default)]
pub(super) struct State {
	pub(super) queue: VecDeque<Vec<u8>>,
	pub(super) queued_bytes: usize,
	failure: Option<Failure>,
	phase: Phase,
	pub(super) reader: Option<Waker>,
	pub(super) writer: Option<Waker>,
	pub(super) closer: Option<Waker>,
}

impl State {
	pub(super) fn wake(&mut self) {
		for waker in [&mut self.reader, &mut self.writer, &mut self.closer] {
			if let Some(waker) = waker.take() {
				waker.wake();
			}
		}
	}
	pub(super) fn result(&self) -> io::Result<()> {
		self.failure.as_ref().map_or(Ok(()), |failure| Err(failure.error()))
	}
	pub(super) fn ending(&self) -> bool {
		!matches!(self.phase, Phase::Open)
	}
	pub(super) fn closed(&self) -> bool {
		matches!(self.phase, Phase::Closed | Phase::Unretired(_))
	}
	/// The socket is gone. A retirement that failed keeps saying so.
	pub(super) fn retire(&mut self) {
		if !self.closed() {
			self.phase = Phase::Closed;
		}
	}
	/// Take the next message, or learn how the channel ended. `None` says that
	/// it is open and has nothing yet.
	pub(super) fn read(&mut self) -> Option<io::Result<Option<Vec<u8>>>> {
		if let Some(packet) = self.queue.pop_front() {
			self.queued_bytes -= packet.len();
			return Some(Ok(Some(packet)));
		}
		if let Err(error) = self.result() {
			return Some(Err(error));
		}
		self.ending().then_some(Ok(None))
	}
	/// Record a failure, which ends the channel. Returns whether the socket is
	/// still to be closed.
	pub(super) fn fail(&mut self, failure: Failure) -> bool {
		self.failure.get_or_insert(failure);
		self.end()
	}
	/// End the channel from this side. Returns whether the socket is still to be
	/// closed.
	pub(super) fn close(&mut self) -> bool {
		if self.ending() {
			return false;
		}
		self.queue.clear();
		self.queued_bytes = 0;
		self.end()
	}
	fn end(&mut self) -> bool {
		let open = !self.ending();
		if open {
			self.phase = Phase::Closing;
		}
		self.wake();
		open
	}
	/// Physical retirement failed, which is the channel's failure when it has
	/// none.
	pub(super) fn unretired(&mut self, failure: Failure) {
		self.failure.get_or_insert_with(|| failure.clone());
		self.phase = Phase::Unretired(failure);
		self.wake();
	}
	pub(super) fn retirement(&self) -> io::Result<()> {
		match &self.phase {
			Phase::Unretired(failure) => Err(failure.error()),
			_ => Ok(()),
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	fn received(packets: &[&[u8]]) -> State {
		let mut state = State::default();
		for packet in packets {
			state.queued_bytes += packet.len();
			state.queue.push_back(packet.to_vec());
		}
		state
	}

	fn lost() -> Failure {
		Failure(io::ErrorKind::ConnectionReset, "the channel failed".into())
	}

	#[test]
	fn a_failure_follows_the_messages_that_came_before_it() {
		let mut state = received(&[b"first", b"second"]);
		assert!(state.fail(lost()), "the socket is still open");
		// An `RTCPeerConnection` that fails also closes its channel.
		assert!(!state.close());
		for expected in [b"first".as_slice(), b"second"] {
			assert_eq!(state.read().unwrap().unwrap().unwrap(), expected);
		}
		assert_eq!(state.queued_bytes, 0);
		assert_eq!(
			state.read().unwrap().unwrap_err().kind(),
			io::ErrorKind::ConnectionReset
		);
		assert!(state.result().is_err(), "a writer hears the failure at once");
	}

	#[test]
	fn a_partner_close_ends_the_reader_after_its_messages() {
		let mut state = received(&[b"last"]);
		assert!(state.read().unwrap().unwrap().is_some());
		assert!(state.read().is_none(), "the channel is open");
		state.queue.push_back(Vec::new());
		state.retire();
		assert!(state.closed());
		assert!(state.read().unwrap().unwrap().is_some());
		assert!(state.read().unwrap().unwrap().is_none());
		state.retirement().unwrap();
	}

	#[test]
	fn a_close_from_this_side_abandons_what_nobody_read() {
		let mut state = received(&[b"unread"]);
		assert!(state.close());
		assert!(state.read().unwrap().unwrap().is_none());
		state.unretired(lost());
		assert!(state.read().unwrap().is_err());
		assert!(state.retirement().is_err());
	}
}
