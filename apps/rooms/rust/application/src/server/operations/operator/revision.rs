//! The operator's change bus: one monotonic revision every inventory
//! answer carries, and the asks held until it moves. A hold coalesces a
//! sweep's hundred changes into one word, while the revision itself still
//! advances under every change, because it is the inventory's authority
//! and cannot be batched.
use alloc::{string::ToString, vec::Vec};

/// Held asks one operator keeps.
pub const MAX_WAITING: usize = 256;
/// Held asks one connection keeps. A session shares its connection among
/// the pages attached to it, and a page that left its ask behind frees the
/// place within `HOLD_MS`.
pub const MAX_WAITING_PER_CONNECTION: usize = 8;
/// How long an ask is held before it is answered that nothing moved.
pub const HOLD_MS: u64 = 10_000;
// The answer has to land inside the bound its caller waits.
const _: () = assert!(HOLD_MS < crate::room::authority::REQUEST_TIMEOUT_MS);

/// Why an ask was not held. `Display` is the exact line the caller reads.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Invalid {
	/// This operator already holds `MAX_WAITING` asks.
	WaitingLimit,
	/// This connection already holds `MAX_WAITING_PER_CONNECTION` asks.
	ConnectionLimit,
}
impl core::fmt::Display for Invalid {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		match self {
			Self::WaitingLimit => write!(f, "this Rooms operator already holds {MAX_WAITING} waiting reads"),
			Self::ConnectionLimit => write!(
				f,
				"this connection already holds {MAX_WAITING_PER_CONNECTION} waiting Rooms operator reads"
			),
		}
	}
}
impl core::error::Error for Invalid {}
impl From<Invalid> for alloc::string::String {
	fn from(invalid: Invalid) -> Self {
		invalid.to_string()
	}
}

struct Waiting<C, W> {
	ask: u64,
	connection: C,
	since: u64,
	waiter: W,
}

pub struct Revision<C, W> {
	current: u64,
	/// The last revision told. It trails `current` only under a hold.
	announced: u64,
	holding: u32,
	waiting: Vec<Waiting<C, W>>,
	asks: u64,
}

impl<C, W> Default for Revision<C, W> {
	fn default() -> Self {
		Self {
			current: 0,
			announced: 0,
			holding: 0,
			waiting: Vec::new(),
			asks: 0,
		}
	}
}

/// The revision to answer, and every held ask it answers.
#[derive(Debug, PartialEq, Eq)]
pub struct Woken<W> {
	pub revision: u64,
	pub waiters: Vec<W>,
}

impl<C: Copy + PartialEq, W> Revision<C, W> {
	pub fn current(&self) -> u64 {
		self.current
	}
	/// The revision to answer at once to a caller holding `since`, when its
	/// lists already moved. A `since` this operator never reached came from
	/// another lifetime of the server, and nothing it describes stands.
	pub fn moved(&self, since: u64) -> Option<u64> {
		if since > self.current {
			Some(self.current)
		} else {
			(self.announced > since).then_some(self.announced)
		}
	}
	/// Hold `waiter` until the revision told passes `since`. Answers the ask
	/// to give up by. Call only when `moved` answered nothing.
	pub fn wait(&mut self, connection: C, since: u64, waiter: W) -> Result<u64, Invalid> {
		if self.waiting.len() >= MAX_WAITING {
			return Err(Invalid::WaitingLimit);
		}
		let own = self.waiting.iter().filter(|held| held.connection == connection).count();
		if own >= MAX_WAITING_PER_CONNECTION {
			return Err(Invalid::ConnectionLimit);
		}
		self.asks += 1;
		self.waiting.push(Waiting {
			ask: self.asks,
			connection,
			since,
			waiter,
		});
		Ok(self.asks)
	}
	/// Stop holding `ask`. Answers its waiter unless it was already woken.
	pub fn give_up(&mut self, ask: u64) -> Option<W> {
		let at = self.waiting.iter().position(|held| held.ask == ask)?;
		Some(self.waiting.swap_remove(at).waiter)
	}
	/// Stop holding every ask of a connection that ended.
	pub fn closed(&mut self, connection: C) {
		self.waiting.retain(|held| held.connection != connection);
	}
	/// Something an inventory reads changed. Answers the asks to wake,
	/// none while a hold is coalescing the word.
	pub fn note(&mut self) -> Woken<W> {
		self.current += 1;
		self.tell()
	}
	/// Coalesce the word of the changes until the matching release.
	pub fn hold(&mut self) {
		self.holding += 1;
	}
	/// Release one hold. The last one wakes the asks it kept waiting.
	pub fn release_hold(&mut self) -> Woken<W> {
		self.holding = self.holding.saturating_sub(1);
		self.tell()
	}
	fn tell(&mut self) -> Woken<W> {
		let mut waiters = Vec::new();
		if self.holding == 0 && self.announced != self.current {
			self.announced = self.current;
			let mut at = 0;
			while at < self.waiting.len() {
				if self.waiting[at].since < self.announced {
					waiters.push(self.waiting.swap_remove(at).waiter);
				} else {
					at += 1;
				}
			}
		}
		Woken {
			revision: self.announced,
			waiters,
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use alloc::vec;

	#[test]
	fn every_invalid_variant_displays_its_operator_line() {
		assert_eq!(
			Invalid::WaitingLimit.to_string(),
			alloc::format!("this Rooms operator already holds {MAX_WAITING} waiting reads")
		);
		assert_eq!(
			Invalid::ConnectionLimit.to_string(),
			alloc::format!("this connection already holds {MAX_WAITING_PER_CONNECTION} waiting Rooms operator reads")
		);
	}
	#[test]
	fn a_change_wakes_the_asks_it_passed_and_keeps_the_rest() {
		let mut revision: Revision<u16, &str> = Revision::default();
		assert_eq!(revision.moved(0), None);
		revision.wait(1, 0, "a").unwrap();
		revision.wait(2, 0, "b").unwrap();
		let woken = revision.note();
		assert_eq!((woken.revision, woken.waiters.len()), (1, 2));
		assert_eq!(revision.moved(0), Some(1));
		assert_eq!(revision.moved(1), None);
		// A caller ahead of what was told waits for the word that passes it.
		revision.hold();
		assert_eq!(revision.note().waiters, Vec::<&str>::new());
		assert_eq!(revision.note().waiters, Vec::<&str>::new());
		assert_eq!(
			(revision.current(), revision.moved(1), revision.moved(3)),
			(3, None, None)
		);
		revision.wait(1, 1, "behind").unwrap();
		revision.wait(1, 3, "level").unwrap();
		assert_eq!(
			revision.release_hold(),
			Woken {
				revision: 3,
				waiters: vec!["behind"]
			}
		);
		assert_eq!(revision.release_hold().waiters, Vec::<&str>::new());
		assert_eq!(revision.note().waiters, vec!["level"]);
	}
	#[test]
	fn a_revision_from_another_lifetime_is_answered_at_once() {
		let mut revision: Revision<u16, &str> = Revision::default();
		revision.note();
		assert_eq!(revision.moved(57), Some(1));
	}
	#[test]
	fn held_asks_are_bounded_and_given_up_by_ask_or_connection() {
		let mut revision: Revision<usize, usize> = Revision::default();
		let first = revision.wait(0, 0, 0).unwrap();
		for n in 1..MAX_WAITING_PER_CONNECTION {
			revision.wait(0, 0, n).unwrap();
		}
		assert_eq!(revision.wait(0, 0, 99), Err(Invalid::ConnectionLimit));
		assert_eq!(revision.give_up(first), Some(0));
		assert_eq!(revision.give_up(first), None);
		revision.wait(0, 0, 99).unwrap();
		revision.closed(0);
		for n in 0..MAX_WAITING {
			revision.wait(1 + n / MAX_WAITING_PER_CONNECTION, 0, n).unwrap();
		}
		assert_eq!(revision.wait(usize::MAX, 0, 0), Err(Invalid::WaitingLimit));
		assert_eq!(revision.note().waiters.len(), MAX_WAITING);
	}
}
