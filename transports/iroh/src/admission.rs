//! Accept admission: incoming connections on their way to a first stream, and
//! the raw connections the loop has not claimed. The caller holds the queue's
//! mutex across generation checks and queue mutations. Async establishments
//! carry only a generation token.

use super::{ACCEPT_QUEUE_BOUND, AcceptedRaw, EV_ACCEPT, Readiness};
use iroh::Endpoint;
use iroh::endpoint::Incoming;
use std::collections::VecDeque;
use std::sync::Arc;
use std::time::Duration;
use tokio::task::JoinSet;

/// Incoming connections working toward their first stream. Each runs on its
/// own task, so a dialer that stalls its handshake or never opens a stream
/// delays no other dialer. At most `ACCEPT_QUEUE_BOUND` are in flight, and an
/// incoming connection past that is refused.
pub(crate) struct Establishing<G> {
	tasks: JoinSet<(G, Option<AcceptedRaw>)>,
}

impl<G: Send + 'static> Establishing<G> {
	pub(crate) fn new() -> Self {
		Self { tasks: JoinSet::new() }
	}

	/// The next connection that has its first bidirectional stream, or `None`
	/// once the endpoint is closed. `admit` decides each incoming connection
	/// as it arrives, and the token it grants returns with the connection.
	/// `deadline` covers the handshake and the first stream together.
	///
	/// Dropping this future loses nothing: establishments in flight stay in
	/// `self` for the next call.
	pub(crate) async fn next(
		&mut self,
		ep: &Endpoint,
		deadline: Duration,
		mut admit: impl FnMut() -> Option<G>,
	) -> Option<(G, AcceptedRaw)> {
		loop {
			tokio::select! {
				incoming = ep.accept() => {
					let incoming = incoming?;
					match admit() {
						Some(token) if self.tasks.len() < ACCEPT_QUEUE_BOUND => {
							self.tasks.spawn(async move { (token, establish(incoming, deadline).await) });
						}
						_ => incoming.refuse(),
					}
				}
				Some(done) = self.tasks.join_next() => {
					if let Ok((token, Some(raw))) = done {
						return Some((token, raw));
					}
				}
			}
		}
	}
}

/// Carry one incoming connection through its handshake to its first
/// bidirectional stream. Unsolicited datagrams, failed handshakes, and dialers
/// that stall are routine, and each ends here by dropping its connection.
async fn establish(incoming: Incoming, deadline: Duration) -> Option<AcceptedRaw> {
	let established = async {
		let conn = incoming.accept().ok()?.await.ok()?;
		let (send, recv) = conn.accept_bi().await.ok()?;
		Some(AcceptedRaw { conn, send, recv })
	};
	tokio::time::timeout(deadline, established).await.ok().flatten()
}

pub(crate) struct Queue<T> {
	enabled: bool,
	generation: u64,
	ready: VecDeque<T>,
	readiness: Arc<Readiness>,
}

impl<T> Queue<T> {
	pub(crate) fn new(readiness: Arc<Readiness>) -> Self {
		Self {
			enabled: true,
			generation: 1,
			ready: VecDeque::new(),
			readiness,
		}
	}

	pub(crate) fn generation(&self) -> Option<u64> {
		self.enabled.then_some(self.generation)
	}

	/// The token for a connection arriving now, or `None` while admission is
	/// sealed or the queue has no room for what the connection would become.
	pub(crate) fn admission(&self) -> Option<u64> {
		self.generation().filter(|_| self.ready.len() < ACCEPT_QUEUE_BOUND)
	}

	pub(crate) fn set_enabled(&mut self, enabled: bool) -> VecDeque<T> {
		self.enabled = enabled;
		if enabled {
			self.generation = self.generation.checked_add(1).expect("admission generation exhausted");
		}
		std::mem::take(&mut self.ready)
	}

	pub(crate) fn push(&mut self, generation: u64, value: T) -> bool {
		if self.generation() != Some(generation) || self.ready.len() == ACCEPT_QUEUE_BOUND {
			return false;
		}
		self.ready.push_back(value);
		self.readiness.signal(0, EV_ACCEPT);
		true
	}

	/// Keep level readiness live until the last raw connection is claimed.
	pub(crate) fn pop(&mut self) -> Option<T> {
		let value = self.ready.pop_front()?;
		if !self.ready.is_empty() {
			self.readiness.signal(0, EV_ACCEPT);
		}
		Some(value)
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn stopped_and_old_generation_completions_cannot_reenter() {
		let readiness = Readiness::new().unwrap();
		let mut queue = Queue::new(readiness.clone());
		let old = queue.generation().unwrap();
		for id in 0..super::super::ACCEPT_QUEUE_BOUND {
			assert!(queue.push(old, id));
		}
		assert!(!queue.push(old, 999));
		assert_eq!(queue.set_enabled(false).len(), super::super::ACCEPT_QUEUE_BOUND);
		assert_eq!(queue.generation(), None);
		assert!(!queue.push(old, 1000));
		queue.set_enabled(true);
		assert!(!queue.push(old, 1001));
		assert_eq!(queue.pop(), None);
		assert!(queue.push(queue.generation().unwrap(), 1002));
		assert_eq!(queue.pop(), Some(1002));
	}

	#[test]
	fn partial_claim_keeps_accept_readiness_live() {
		let readiness = Readiness::new().unwrap();
		let mut queue = Queue::new(readiness.clone());
		let generation = queue.generation().unwrap();
		for id in 0..super::super::ACCEPT_QUEUE_BOUND {
			assert!(queue.push(generation, id));
		}
		for id in 0..super::super::ACCEPT_QUEUE_BOUND {
			let events = crate::ffi_handles::drain_records(&readiness, 1);
			assert_eq!(events.len(), 1);
			assert_eq!(events[0].events, EV_ACCEPT);
			assert_eq!(queue.pop(), Some(id));
		}
		assert_eq!(queue.pop(), None);
		assert!(crate::ffi_handles::drain_records(&readiness, 1).is_empty());
	}
}
