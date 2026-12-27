//! Endpoint shutdown: release's waits run as one task that reports once.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, OnceLock};

/// The state behind a sidecar's `endpoint_shutdown`: whether the one task
/// that waits as release would has started, and whether it has finished.
#[derive(Default)]
pub struct Shutdown(OnceLock<Arc<AtomicBool>>);

impl Shutdown {
	/// Whether the shutdown task has finished. The first call runs `start`,
	/// which spawns that task and moves the report into it.
	pub fn poll(&self, start: impl FnOnce(ShutdownReport)) -> bool {
		self.0
			.get_or_init(|| {
				let finished = Arc::new(AtomicBool::new(false));
				start(ShutdownReport {
					finished: finished.clone(),
					announce: None,
				});
				finished
			})
			.load(Ordering::Acquire)
	}
}

/// The shutdown task's one report. It is made when the task ends, however it
/// ends, so a wait that panicked still releases whoever waits for the report,
/// and endpoint release then reports what failed.
pub struct ShutdownReport {
	finished: Arc<AtomicBool>,
	announce: Option<Box<dyn FnOnce() + Send>>,
}

impl ShutdownReport {
	/// Run `announce` after the report is made, which is how the sidecar
	/// publishes its readiness record.
	pub fn announcing(mut self, announce: impl FnOnce() + Send + 'static) -> Self {
		self.announce = Some(Box::new(announce));
		self
	}
}

impl Drop for ShutdownReport {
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

	#[test]
	fn the_first_poll_starts_once_and_the_report_finishes_it_even_through_a_panic() {
		let shutdown = Shutdown::default();
		let announced = Arc::new(AtomicUsize::new(0));
		let mut held = None;
		for _ in 0..2 {
			let finished = shutdown.poll(|report| {
				let announced = announced.clone();
				held = Some(report.announcing(move || {
					announced.fetch_add(1, Ordering::Relaxed);
				}));
			});
			assert!(!finished);
		}
		let report = held.take().expect("the first poll starts the task");
		let task = std::thread::spawn(move || {
			let _report = report;
			panic!("forced shutdown panic");
		});
		assert!(task.join().is_err());
		assert!(shutdown.poll(|_| unreachable!("the task started once")));
		assert_eq!(announced.load(Ordering::Relaxed), 1);
	}
}
