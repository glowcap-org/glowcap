//! The readiness channel behind each sidecar's readiness fd: a self-pipe for
//! wake hints and the queue of pending records that carries the state.

use std::collections::{HashMap, VecDeque, hash_map::Entry};
use std::io::{Read, Write};
use std::marker::PhantomData;
use std::mem::MaybeUninit;
use std::os::unix::net::UnixStream;
use std::sync::{Arc, Mutex};

/// One endpoint's readiness channel: the self-pipe the loop polls plus the
/// authoritative queue of pending records. Wake bytes are coalescing hints.
/// Records, not byte counts, carry state.
///
/// `E` is the sidecar's own `#[repr(C)]` record, built from `(subject, events)`
/// only as `drain` writes it out, so each C ABI keeps its own layout type over
/// one shared queue.
///
/// `SUBJECT_MASK` selects event bits that identify independent subject spaces.
/// A sidecar with just one space can coalesce on the number alone.
pub struct Readiness<E, const SUBJECT_MASK: u32 = 0> {
	/// The read half, the only half that crosses the sidecar boundary.
	pub reader: UnixStream,
	writer: UnixStream,
	queue: Mutex<ReadyQueue>,
	// A record is produced at drain time and never stored, so the marker is a
	// function type: the channel stays `Send` and `Sync` whatever `E` is.
	event: PhantomData<fn() -> E>,
}

#[derive(Clone, Copy, Eq, Hash, PartialEq)]
struct ReadyKey {
	subject: usize,
	namespace: u32,
}

#[derive(Default)]
struct ReadyQueue {
	order: VecDeque<ReadyKey>,
	events: HashMap<ReadyKey, u32>,
}

impl ReadyQueue {
	fn len(&self) -> usize {
		self.order.len()
	}

	fn is_empty(&self) -> bool {
		self.order.is_empty()
	}

	fn push_or_coalesce(&mut self, key: ReadyKey, events: u32) {
		match self.events.entry(key) {
			Entry::Occupied(mut pending) => *pending.get_mut() |= events,
			Entry::Vacant(slot) => {
				self.order.push_back(key);
				slot.insert(events);
			}
		}
	}

	fn pop_front(&mut self) -> Option<(usize, u32)> {
		let key = self.order.pop_front()?;
		let events = self.events.remove(&key)?;
		Some((key.subject, events))
	}
}

impl<E: From<(usize, u32)>, const SUBJECT_MASK: u32> Readiness<E, SUBJECT_MASK> {
	pub fn new() -> Option<Arc<Self>> {
		let (reader, writer) = UnixStream::pair().ok()?;
		reader.set_nonblocking(true).ok()?;
		writer.set_nonblocking(true).ok()?;
		// Only the read half crosses the sidecar boundary. Make misuse fail at
		// the fd instead of allowing a caller to manufacture spurious wakes.
		reader.shutdown(std::net::Shutdown::Write).ok()?;
		Some(Arc::new(Readiness {
			reader,
			writer,
			queue: Mutex::default(),
			event: PhantomData,
		}))
	}

	/// Best-effort self-pipe wake used both when publishing an event and when a
	/// short drain leaves queued records. `WouldBlock` is safe to discard because
	/// it means the pipe is full of unread bytes, which makes the read fd already
	/// poll-readable. An interrupted write has no such guarantee and is retried.
	fn nudge(&self) {
		loop {
			match (&self.writer).write(&[1]) {
				Ok(_) => return,
				Err(err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
				Err(err) if err.kind() == std::io::ErrorKind::WouldBlock => return,
				// The read half is gone, so there is no live poller left to wake.
				Err(_) => return,
			}
		}
	}

	pub fn signal(&self, subject: usize, events: u32) {
		let key = ReadyKey {
			subject,
			namespace: events & SUBJECT_MASK,
		};
		let mut queue = self.queue.lock().unwrap();
		let needs_wake = queue.is_empty();
		queue.push_or_coalesce(key, events);
		drop(queue);
		// A nonempty queue already has a wake in flight or a consumer
		// draining it. A partial drain restores the wake for any leftovers.
		if needs_wake {
			self.nudge();
		}
	}

	/// Clear coalesced wake bytes before draining authoritative records. A signal
	/// racing this operation either joins this drain or leaves a byte for the next
	/// poll. A short record drain re-nudges the fd for its remaining backlog.
	///
	/// `dest` may hold anything on entry. When this returns `n`, its first `n`
	/// slots are initialized records and the rest are untouched.
	pub fn drain(&self, dest: &mut [MaybeUninit<E>]) -> usize {
		let mut wake = [0u8; 256];
		let mut reader = &self.reader;
		loop {
			match reader.read(&mut wake) {
				Ok(0) => break,
				Ok(_) => {}
				Err(err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
				Err(_) => break,
			}
		}

		let mut queue = self.queue.lock().unwrap();
		let count = dest.len().min(queue.len());
		for slot in dest.iter_mut().take(count) {
			slot.write(E::from(queue.pop_front().unwrap()));
		}
		let remaining = !queue.is_empty();
		drop(queue);
		if remaining {
			self.nudge();
		}
		count
	}

	/// How many records wait to be drained. Test support for the sidecars'
	/// coalescing proofs, behind the `test-support` feature.
	#[cfg(feature = "test-support")]
	pub fn pending_len(&self) -> usize {
		self.queue.lock().unwrap().len()
	}

	/// Fill the wake pipe until a write would block, so a test can show that a
	/// full pipe is already a readable wakeup. Behind the `test-support` feature.
	#[cfg(feature = "test-support")]
	pub fn fill_wake_pipe(&self) {
		let fill = [1u8; 4096];
		let mut writer = &self.writer;
		loop {
			match writer.write(&fill) {
				Ok(_) => {}
				Err(err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
				Err(err) if err.kind() == std::io::ErrorKind::WouldBlock => return,
				Err(err) => panic!("unexpected self-pipe fill error: {err}"),
			}
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	fn take_wakes(mut reader: &UnixStream) -> usize {
		let mut bytes = Vec::new();
		let err = reader.read_to_end(&mut bytes).unwrap_err();
		assert_eq!(err.kind(), std::io::ErrorKind::WouldBlock);
		bytes.len()
	}

	#[test]
	fn a_burst_needs_one_wake_and_a_partial_drain_rearms_it() {
		let ready = Readiness::<(usize, u32)>::new().unwrap();
		for subject in 0..32 {
			ready.signal(subject, 1);
			ready.signal(subject, 2);
		}
		assert_eq!(take_wakes(&ready.reader), 1);
		let mut events = [MaybeUninit::uninit(); 32];
		assert_eq!(ready.drain(&mut events[..1]), 1);
		ready.signal(1, 4);
		assert_eq!(take_wakes(&ready.reader), 1);
		assert_eq!(ready.drain(&mut events), 31);
		assert_eq!(take_wakes(&ready.reader), 0);
		ready.signal(0, 1);
		assert_eq!(take_wakes(&ready.reader), 1);
	}
}
