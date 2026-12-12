//! In-memory authority for one pending turn's private continuation.
//!
//! This module decides only whether an exact redemption may replace the
//! current route. Its caller must authenticate the requester, prove the new
//! route and commit its act authority and reply route before acknowledging the
//! transition. The issuer holds verifiers and only the latest receipt.

use crate::bot::{ledger::TurnId, rooms::Scope};
use rooms_application::content::session::records::continuation::AttemptId;
use std::{fmt, num::NonZeroU64, time::Instant};

/// An opaque verifier for one continuation generation.
///
/// Callers should derive verifiers from independent random secrets. The
/// secret bytes are intentionally unavailable after construction and are
/// redacted from formatting.
#[derive(Clone, Copy)]
pub struct Verifier([u8; 32]);

impl Verifier {
	pub fn from_bytes(bytes: [u8; 32]) -> Self {
		Self(bytes)
	}

	fn matches(&self, other: &Self) -> bool {
		let mut difference = 0u8;
		for (left, right) in self.0.iter().zip(other.0.iter()) {
			difference |= *left ^ *right;
		}
		difference == 0
	}
}

impl PartialEq for Verifier {
	fn eq(&self, other: &Self) -> bool {
		self.matches(other)
	}
}

impl Eq for Verifier {}

impl fmt::Debug for Verifier {
	fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
		f.write_str("Verifier([redacted])")
	}
}

struct Active {
	destination: Scope,
	verifier: Verifier,
	generation: NonZeroU64,
	fenced_through: u64,
}

struct Receipt {
	attempt: AttemptId,
	predecessor: Verifier,
}

/// The one-turn issuer state. At most one active route and one retry receipt
/// are retained, regardless of how many replacements this turn has seen.
pub struct Issuer {
	turn: TurnId,
	deadline: Instant,
	active: Option<Active>,
	receipt: Option<Receipt>,
}

/// Why a redemption did not commit.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
	Closed,
	InvalidDestination,
	OperationConflict,
	WrongPredecessor,
	Fenced,
	Exhausted,
	SameDestination,
	UnchangedVerifier,
}

/// A state transition returned to the owner that commits the route change.
pub enum Redemption {
	Committed { generation: NonZeroU64, replayed: bool },
	Refused(Refusal),
}

/// What is known of a staged redemption after its inbox ended.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Verification {
	Committed(NonZeroU64),
	CannotCommit(NonZeroU64),
	Refused(Refusal),
}

impl Issuer {
	/// Start one issuer with a caller-owned hard deadline.
	///
	/// `created_at` and `deadline` must come from the caller's monotonic clock.
	/// A non-positive lifetime is rejected. The issuer does not read a clock.
	pub fn new(
		turn: TurnId,
		destination: Scope,
		verifier: Verifier,
		created_at: Instant,
		deadline: Instant,
	) -> Option<Self> {
		(deadline > created_at && direct(&destination)).then_some(Self {
			turn,
			deadline,
			active: Some(Active {
				destination,
				verifier,
				generation: NonZeroU64::MIN,
				fenced_through: 0,
			}),
			receipt: None,
		})
	}

	pub fn turn(&self) -> TurnId {
		self.turn
	}

	pub fn deadline(&self) -> Instant {
		self.deadline
	}

	/// Try to move this turn to a newly proved destination.
	///
	/// The caller proves the route first. Each new replacement in this
	/// generation uses a new ordinal and successor verifier. An exact retry
	/// on the active route recovers the generation of the original commit.
	pub fn redeem(
		&mut self,
		now: Instant,
		attempt: AttemptId,
		destination: Scope,
		predecessor: Verifier,
		successor: Verifier,
	) -> Redemption {
		if now >= self.deadline {
			self.close();
			return Redemption::Refused(Refusal::Closed);
		}
		let Some(active) = self.active.as_ref() else {
			return Redemption::Refused(Refusal::Closed);
		};
		if !direct(&destination) || !active.destination.same_grant(&destination) {
			return Redemption::Refused(Refusal::InvalidDestination);
		}

		if let Some(receipt) = self.receipt.as_ref().filter(|receipt| receipt.attempt == attempt) {
			if active.destination == destination
				&& receipt.predecessor.matches(&predecessor)
				&& active.verifier.matches(&successor)
			{
				return Redemption::Committed {
					generation: active.generation,
					replayed: true,
				};
			}
			return Redemption::Refused(Refusal::OperationConflict);
		}

		if active.generation != attempt.generation {
			return Redemption::Refused(Refusal::WrongPredecessor);
		}
		if attempt.ordinal.get() <= active.fenced_through {
			return Redemption::Refused(Refusal::Fenced);
		}
		if !active.verifier.matches(&predecessor) {
			return Redemption::Refused(Refusal::WrongPredecessor);
		}
		if active.destination == destination {
			return Redemption::Refused(Refusal::SameDestination);
		}
		if active.verifier.matches(&successor) {
			return Redemption::Refused(Refusal::UnchangedVerifier);
		}

		let Some(generation) = active.generation.checked_add(1) else {
			return Redemption::Refused(Refusal::Exhausted);
		};
		self.active = Some(Active {
			destination,
			verifier: successor,
			generation,
			fenced_through: 0,
		});
		self.receipt = Some(Receipt { attempt, predecessor });
		Redemption::Committed {
			generation,
			replayed: false,
		}
	}

	/// Recover the exact attempt or irrevocably fence it in its generation.
	/// The caller separately proves the recovery request to this turn's issuer.
	pub fn verify(
		&mut self,
		now: Instant,
		attempt: AttemptId,
		predecessor: Verifier,
		successor: Verifier,
	) -> Verification {
		if now >= self.deadline {
			self.close();
			return Verification::Refused(Refusal::Closed);
		}
		let Some(active) = self.active.as_mut() else {
			return Verification::Refused(Refusal::Closed);
		};
		if let Some(receipt) = self.receipt.as_ref().filter(|receipt| receipt.attempt == attempt) {
			if receipt.predecessor.matches(&predecessor) && active.verifier.matches(&successor) {
				return Verification::Committed(active.generation);
			}
			return Verification::Refused(Refusal::OperationConflict);
		}
		if active.generation != attempt.generation || !active.verifier.matches(&predecessor) {
			return Verification::Refused(Refusal::WrongPredecessor);
		}
		active.fenced_through = active.fenced_through.max(attempt.ordinal.get());
		Verification::CannotCommit(active.generation)
	}

	/// Retire the current route once the owner closes this turn or loses custody.
	pub fn close(&mut self) -> Option<Scope> {
		self.receipt = None;
		self.active.take().map(|active| active.destination)
	}
}

fn direct(scope: &Scope) -> bool {
	scope.kind() == crate::bot::rooms::Kind::Direct && scope.valid()
}

#[cfg(test)]
#[path = "continuation/tests.rs"]
mod tests;
