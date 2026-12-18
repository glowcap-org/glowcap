//! Freshness of a local or remote view. Own the data and the clock separately.
use crate::{abi_constants_gen as abi, sys::host as ffi};
use std::num::NonZeroU64;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ObservationState {
	Waiting,
	Current,
	Stale,
	Unavailable,
	Closed,
}

fn state(value: u32) -> ObservationState {
	match value {
		abi::OBSERVER_WAITING => ObservationState::Waiting,
		abi::OBSERVER_CURRENT => ObservationState::Current,
		abi::OBSERVER_STALE => ObservationState::Stale,
		abi::OBSERVER_UNAVAILABLE => ObservationState::Unavailable,
		abi::OBSERVER_CLOSED => ObservationState::Closed,
		_ => unreachable!("unknown observer state"),
	}
}

#[derive(Default)]
pub struct Observer([u8; abi::OBSERVER_SIZE]);

impl Observer {
	/// Start before reading. A closed observer issues no further tickets.
	pub fn begin(&mut self, now: u64) -> Option<NonZeroU64> {
		// SAFETY: The ABI receives the entire zero-initialized buffer under an exclusive borrow.
		NonZeroU64::new(unsafe { ffi::glowcap_host_observer_begin(self.0.as_mut_ptr(), now) })
	}
	/// Report the source's verdict for this ticket. Check age before use.
	pub fn finish(&mut self, ticket: NonZeroU64, evidence: Evidence) -> ObservationState {
		// SAFETY: The observer owns the writable ABI storage and finish retains no pointers.
		state(unsafe {
			ffi::glowcap_host_observer_finish(
				self.0.as_mut_ptr(),
				ticket.get(),
				evidence.available.into(),
				evidence.changed.into(),
				evidence.resync.into(),
			)
		})
	}
	pub fn invalidate(&mut self) {
		// SAFETY: The private buffer is exclusively borrowed for the synchronous update.
		unsafe { ffi::glowcap_host_observer_invalidate(self.0.as_mut_ptr()) }
	}
	pub fn close(&mut self) {
		// SAFETY: Close writes the borrowed storage in place and frees nothing.
		unsafe { ffi::glowcap_host_observer_close(self.0.as_mut_ptr()) }
	}
	pub fn state(&self, now: u64, max_age: u64) -> ObservationState {
		// SAFETY: State only reads the full buffer and retains no pointer.
		state(unsafe { ffi::glowcap_host_observer_state(self.0.as_ptr(), now, max_age) })
	}
}

#[derive(Clone, Copy)]
pub struct Evidence {
	pub available: bool,
	pub changed: bool,
	pub resync: bool,
}

#[test]
fn observer_projects_the_host_verdict() {
	let mut observer = Observer::default();
	let ticket = observer.begin(7).unwrap();
	let stable = Evidence {
		available: true,
		changed: false,
		resync: false,
	};
	assert_eq!(observer.finish(ticket, stable), ObservationState::Current);
	assert_eq!(observer.state(12, 5), ObservationState::Stale);
	let late = observer.begin(13).unwrap();
	observer.invalidate();
	assert_eq!(observer.finish(late, stable), ObservationState::Stale);
	observer.close();
	assert_eq!(observer.begin(14), None);
}
