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

/// An explicit close seals admission even when its task cannot start. A
/// second close in a usable runtime must finish that same native barrier.
#[test]
fn public_close_can_resume_after_a_missing_timer() {
	let without_time = tokio::runtime::Builder::new_current_thread()
		.enable_io()
		.build()
		.unwrap();
	let local = tokio::task::LocalSet::new();
	let lp = LoopShared::open(sys::DRIVER_DEFAULT_HANDSHAKE_MS, sys::DRIVER_DEFAULT_SETTLE_MS).unwrap();
	let host = crate::Host::from_shared(lp.wrapper_host().unwrap());
	let refused = local
		.block_on(&without_time, host.close(PendingWork::Cancel))
		.unwrap_err();
	assert!(refused.to_string().contains("time"), "{refused}");
	assert!(!lp.close_task_started.get());
	let runtime = tokio::runtime::Builder::new_current_thread()
		.enable_all()
		.build()
		.unwrap();
	local.block_on(&runtime, host.close(PendingWork::Cancel)).unwrap();
	assert!(lp.released.get());
}
