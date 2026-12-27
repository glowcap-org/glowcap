//! Runtime plumbing shared by the Rust transport sidecars (ADR-0021, ADR-0035).
//!
//! Each sidecar wraps an async crate behind a synchronous C ABI, and four
//! pieces of that shape are the same whichever crate sits behind it:
//!
//! * `RuntimeOwner` holds the endpoint's private Tokio runtime and runs one C
//!   call on it, even when the call arrives from inside another runtime.
//! * `TaskBarrier` lets a task outlive the handle that spawned it and still
//!   report its outcome to endpoint release.
//! * `Readiness` is the self-pipe plus coalescing record queue behind each
//!   sidecar's readiness fd.
//! * `Shutdown` runs release's waits as one task that reports once.
//!
//! Nothing here names a transport or exports a C symbol. Each sidecar keeps its
//! own `#[repr(C)]` readiness record and its own `glowcap_*_sidecar_*` family.
//! `Readiness` is generic over that record so the queue is shared and the C
//! layout is not.

mod barrier;
mod readiness;
mod runtime;
mod shutdown;

pub use barrier::{TaskBarrier, TaskFailure, TaskPermit};
pub use readiness::Readiness;
pub use runtime::RuntimeOwner;
pub use shutdown::{Shutdown, ShutdownReport};

/// Run a sidecar's teardown and answer the C caller's status: `0` when it
/// finished, `-1` when it failed or panicked. A panic may never cross the C
/// frame, so this is the one place a release path catches it.
pub fn teardown_status<E>(f: impl FnOnce() -> Result<(), E>) -> i32 {
	match std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)) {
		Ok(Ok(())) => 0,
		Ok(Err(_)) | Err(_) => -1,
	}
}

#[cfg(test)]
mod teardown_tests {
	use super::teardown_status;

	#[test]
	fn teardown_panics_become_failures() {
		assert_eq!(teardown_status(|| Ok::<(), ()>(())), 0);
		assert_eq!(
			teardown_status(|| -> Result<(), ()> { panic!("forced teardown panic") }),
			-1
		);
	}
}
