//! Endpoint shutdown: release's waits run as one task that reports once.

use std::future::Future;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, OnceLock};

use crate::RuntimeOwner;

/// The state behind a sidecar's `endpoint_shutdown`: whether the one task
/// that waits as release would has started, and whether it has finished.
#[derive(Default)]
pub struct Shutdown(OnceLock<Arc<AtomicBool>>);

impl Shutdown {
	/// Whether the shutdown task has finished. The first call takes the wait
	/// and its announcement from `start` and spawns the task on `rt`. The
	/// task announces once when the wait ends, however it ends, so a wait
	/// that panicked still wakes whoever waits for the announcement. Endpoint
	/// release then runs the waits itself and reports what failed.
	pub fn poll<W, A>(&self, rt: &RuntimeOwner, start: impl FnOnce() -> (W, A)) -> bool
	where
		W: Future<Output = ()> + Send + 'static,
		A: FnOnce() + Send + 'static,
	{
		self.0
			.get_or_init(|| {
				let finished = Arc::new(AtomicBool::new(false));
				let (wait, announce) = start();
				let report = Report {
					finished: finished.clone(),
					announce: Some(announce),
				};
				drop(rt.spawn(async move {
					let _report = report;
					wait.await;
				}));
				finished
			})
			.load(Ordering::Acquire)
	}
}

/// The shutdown task's one report, made when the task drops it.
struct Report<A: FnOnce()> {
	finished: Arc<AtomicBool>,
	announce: Option<A>,
}

impl<A: FnOnce()> Drop for Report<A> {
	fn drop(&mut self) {
		// Stored first, so whoever the announcement wakes reads a finished shutdown.
		self.finished.store(true, Ordering::Release);
		if let Some(announce) = self.announce.take() {
			announce();
		}
	}
}

#[cfg(test)]
mod shutdown_tests {
	use super::*;
	use std::sync::atomic::AtomicUsize;
	use std::time::{Duration, Instant};

	#[test]
	fn the_first_poll_starts_once_and_a_wait_that_panics_still_finishes_it() {
		let rt = RuntimeOwner::new(
			tokio::runtime::Builder::new_multi_thread()
				.worker_threads(1)
				.build()
				.unwrap(),
		);
		let shutdown = Shutdown::default();
		let announced = Arc::new(AtomicUsize::new(0));
		let (release, held) = tokio::sync::oneshot::channel::<()>();
		let mut held = Some(held);
		for _ in 0..2 {
			let finished = shutdown.poll(&rt, || {
				let held = held.take().expect("the task starts once");
				let announced = announced.clone();
				let wait = async move {
					// tolerant: either end of the channel releases the wait.
					let _ = held.await;
					panic!("forced shutdown panic");
				};
				(wait, move || {
					announced.fetch_add(1, Ordering::Relaxed);
				})
			});
			assert!(!finished);
		}
		assert_eq!(announced.load(Ordering::Relaxed), 0);

		drop(release);
		let deadline = Instant::now() + Duration::from_secs(10);
		while !shutdown.poll(&rt, || -> (std::future::Ready<()>, fn()) {
			unreachable!("the task started once")
		}) {
			assert!(Instant::now() < deadline, "the report never arrived");
			std::thread::sleep(Duration::from_millis(1));
		}
		assert_eq!(announced.load(Ordering::Relaxed), 1);
	}
}
