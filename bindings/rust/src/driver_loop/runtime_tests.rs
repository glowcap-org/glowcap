//! A Tokio runtime built without a driver the loop needs is refused at the call.

use super::*;

/// Tokio panics inside the task that first uses a driver the runtime lacks.
/// The loop refuses at the call instead, and a refused close still releases.
#[test]
fn a_runtime_without_io_or_time_is_refused_at_the_call() {
	for (io, missing) in [(false, "I/O"), (true, "time")] {
		let mut builder = tokio::runtime::Builder::new_current_thread();
		if io {
			builder.enable_io();
		} else {
			builder.enable_time();
		}
		let runtime = builder.build().expect("current-thread runtime");
		let local = tokio::task::LocalSet::new();
		local.block_on(&runtime, async {
			let lp = LoopShared::open(sys::DRIVER_DEFAULT_HANDSHAKE_MS, sys::DRIVER_DEFAULT_SETTLE_MS).unwrap();
			let refused = lp.ensure_started().unwrap_err();
			assert!(refused.to_string().contains(missing), "{refused}");
			assert!(!lp.parked.get(), "a refused start remains retryable");
			lp.close();
			if io {
				assert!(lp.released.get(), "a close that cannot sleep releases at once");
			} else {
				while !lp.released.get() {
					tokio::task::yield_now().await;
				}
			}
		});
	}
}
