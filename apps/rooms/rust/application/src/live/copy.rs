//! The copy: what one follower holds of a live object.
//!
//! A copy changes only by what its host sends. It checks every snapshot and
//! applies every change through the kind's own rules, so a host cannot grow
//! it past the kind's bounds. A send that does not apply retires the copy:
//! the value is consumed, and its holder follows again or shows the line
//! without it.
use super::{Live, Sent, Snapshot, Step};

/// Why a copy was retired.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Retired<R> {
	/// The send did not move the copy to a later revision.
	Stale,
	/// The kind refused the snapshot or one of the step's changes.
	Refused(R),
}
impl<R: core::fmt::Display> core::fmt::Display for Retired<R> {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		match self {
			Self::Stale => f.write_str("the host sent a revision this copy already holds"),
			Self::Refused(refusal) => write!(f, "the host sent a value its kind refuses: {refusal}"),
		}
	}
}
impl<R: core::fmt::Debug + core::fmt::Display> core::error::Error for Retired<R> {}

#[derive(Clone, Debug, PartialEq)]
pub struct Copied<S: Live> {
	state: S,
	revision: u64,
}

impl<S: Live> Copied<S> {
	pub fn new(snapshot: Snapshot<S>) -> Result<Self, Retired<S::Refusal>> {
		snapshot.state.check().map_err(Retired::Refused)?;
		Ok(Self {
			state: snapshot.state,
			revision: snapshot.revision,
		})
	}
	pub fn state(&self) -> &S {
		&self.state
	}
	pub fn revision(&self) -> u64 {
		self.revision
	}

	/// Replace the copy whole. A source sends a snapshot to a follower that
	/// fell behind, so it is never older than what the copy holds.
	pub fn replace(self, snapshot: Snapshot<S>) -> Result<Self, Retired<S::Refusal>> {
		if snapshot.revision < self.revision {
			return Err(Retired::Stale);
		}
		Self::new(snapshot)
	}

	/// Take what the source sent, whichever it is.
	pub fn take(self, sent: Sent<S>) -> Result<Self, Retired<S::Refusal>> {
		match sent {
			Sent::Snapshot(snapshot) => self.replace(snapshot),
			Sent::Step(step) => self.step(step),
		}
	}

	/// Apply one step. Every step moves the copy to a later revision.
	pub fn step(mut self, step: Step<S::Change>) -> Result<Self, Retired<S::Refusal>> {
		if step.revision <= self.revision {
			return Err(Retired::Stale);
		}
		for change in step.changes {
			self.state.apply(change).map_err(Retired::Refused)?;
		}
		self.revision = step.revision;
		Ok(self)
	}
}
