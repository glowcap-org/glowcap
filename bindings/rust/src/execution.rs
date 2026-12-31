//! Platform time for byte-fed execution. Every Host and Session uses one
//! monotonic epoch. The Zig close machine owns the deadlines themselves.

use std::sync::OnceLock;

#[cfg(not(target_arch = "wasm32"))]
pub(crate) use std::time::Instant;
#[cfg(not(target_arch = "wasm32"))]
pub(crate) use tokio::task::yield_now;
#[cfg(not(target_arch = "wasm32"))]
pub(crate) use tokio::time::{sleep, timeout};
#[cfg(target_arch = "wasm32")]
pub(crate) use web_time::Instant;

/// The clock `sleep` and `timeout` wait on, which a Tokio test may pause.
#[cfg(not(target_arch = "wasm32"))]
use tokio::time::Instant as TimerInstant;
#[cfg(target_arch = "wasm32")]
use web_time::Instant as TimerInstant;

/// A fixed end that several waits share.
#[derive(Clone, Copy)]
pub(crate) struct Deadline(TimerInstant);

impl Deadline {
	pub(crate) fn after(duration: std::time::Duration) -> Self {
		Self(TimerInstant::now() + duration)
	}

	pub(crate) fn remaining(self) -> std::time::Duration {
		self.0.saturating_duration_since(TimerInstant::now())
	}
}

/// The Host's clock, which is the one `sleep` and `timeout` wait on.
pub(crate) fn monotonic_ms() -> i64 {
	static EPOCH: OnceLock<Instant> = OnceLock::new();
	let epoch = *EPOCH.get_or_init(Instant::now);
	#[cfg(not(target_arch = "wasm32"))]
	let now = TimerInstant::now().into_std();
	#[cfg(target_arch = "wasm32")]
	let now = TimerInstant::now();
	i64::try_from(now.saturating_duration_since(epoch).as_millis()).unwrap_or(i64::MAX)
}

/// A LocalSet can be polled again in the same browser microtask queue.
/// Give transport events and timers a task turn between drain batches.
#[cfg(target_arch = "wasm32")]
pub(crate) async fn yield_now() {
	gloo_timers::future::TimeoutFuture::new(0).await;
}

#[cfg(target_arch = "wasm32")]
pub(crate) async fn sleep(duration: std::time::Duration) {
	// Browser timers accept signed 32-bit milliseconds. Split long waits and
	// round sub-millisecond tails upward instead of expiring a deadline early.
	// Dropping TimeoutFuture cancels the registered browser callback.
	let started = Instant::now();
	loop {
		let remaining = duration.saturating_sub(started.elapsed());
		if remaining.is_zero() {
			return;
		}
		let millis = remaining.as_nanos().div_ceil(1_000_000).min(i32::MAX as u128) as u32;
		gloo_timers::future::TimeoutFuture::new(millis).await;
	}
}

#[cfg(target_arch = "wasm32")]
pub(crate) async fn timeout<F: std::future::Future>(
	duration: std::time::Duration,
	future: F,
) -> std::result::Result<F::Output, ()> {
	// Match the native timeout's ready-operation precedence. Losing the race
	// drops the operation or timer before the caller resumes.
	tokio::select! {
		biased;
		result = future => Ok(result),
		() = sleep(duration) => Err(()),
	}
}
