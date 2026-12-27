//! Release of the single construction reference. The C netlayer closes
//! after its last lease and drains admitted writes first. A separate close
//! would interrupt that drain or shut down a driver's installed endpoint.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use super::{check_iroh, join_iroh_task};
use crate::sys::iroh::{self as ffi, GlowcapIrohNetlayer};
use crate::{Error, Result, sys};

/// An unclaimed worker result reaches the process journal even when the
/// caller drops the join handle before the blocking call completes.
struct ReleaseReport(Option<Error>);

impl ReleaseReport {
	fn claim(mut self) -> Result<()> {
		self.0.take().map_or(Ok(()), Err)
	}
}

impl Drop for ReleaseReport {
	fn drop(&mut self) {
		if let Some(error) = self.0.take() {
			crate::record_runtime_failure(crate::FailureLayer::Transport, "iroh-netlayer-finalize", error);
		}
	}
}

pub(super) struct NetlayerRaw {
	pub(super) raw: *mut GlowcapIrohNetlayer,
	released: AtomicBool,
}

// SAFETY: an outgoing stream shares the endpoint with a dispatcher only
// for internally synchronized sidecar calls. The dispatcher joins before
// explicit release. Provider registration consumes the endpoint before a
// dispatcher can start, so its adapter is initialized by a single caller.
unsafe impl Send for NetlayerRaw {}
// SAFETY: as for Send. The last Arc alone owns fallback cleanup.
unsafe impl Sync for NetlayerRaw {}

impl NetlayerRaw {
	pub(super) fn new(raw: *mut GlowcapIrohNetlayer) -> Self {
		Self {
			raw,
			released: AtomicBool::new(false),
		}
	}

	pub(super) async fn release(self: &Arc<Self>) -> Result<()> {
		// The worker owns a reference before the first await. Cancelling the
		// waiter leaves even a queued release off the executor thread.
		let owner = Arc::clone(self);
		let task = tokio::task::spawn_blocking(move || owner.finish());
		join_iroh_task(task, "iroh release task").await?.claim()
	}

	fn finish(&self) -> ReleaseReport {
		if self.released.swap(true, Ordering::AcqRel) {
			return ReleaseReport(Some(Error::from_code(sys::ERR_CLOSED)));
		}
		// SAFETY: only the worker or the last Arc if the worker never ran
		// releases this construction reference. The dispatcher has retired.
		let code =
			unsafe { ffi::glowcap_iroh_netlayer_release(self.raw, core::ptr::null_mut(), 0, core::ptr::null_mut()) };
		ReleaseReport(check_iroh(crate::sys::release_result_code(code)).err())
	}
}

impl Drop for NetlayerRaw {
	fn drop(&mut self) {
		// Last resort for a dropped stream or a runtime that discarded the job.
		if !*self.released.get_mut() {
			drop(self.finish());
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::driver_loop::{DriverLoop, DriverLoopOptions};
	use crate::iroh::{Config, Netlayer, Reachability};
	use std::time::Duration;

	#[test]
	fn cancelling_install_leaves_the_driver_live_and_the_queued_release_on_its_worker() {
		let runtime = tokio::runtime::Builder::new_current_thread()
			.max_blocking_threads(1)
			.enable_all()
			.build()
			.unwrap();
		runtime.block_on(async {
			let driver = DriverLoop::open(
				&crate::Context::new().unwrap(),
				&[0x51; 64],
				DriverLoopOptions::default(),
			)
			.unwrap();
			let endpoint = Netlayer::from_seed(Config::new(Reachability::Direct), [0x51; 32])
				.await
				.unwrap();
			let owner = Arc::downgrade(&endpoint.raw);
			// Hold the only worker so installation can commit, but release cannot start.
			let (resume, held) = std::sync::mpsc::channel();
			let blocker = tokio::task::spawn_blocking(move || held.recv_timeout(Duration::from_secs(5)).unwrap());
			let mut install = Box::pin(endpoint.install(&driver));
			let mut cx = std::task::Context::from_waker(std::task::Waker::noop());
			assert!(install.as_mut().poll(&mut cx).is_pending());
			drop(install);
			assert!(driver.has_transport("iroh").unwrap());
			assert_eq!(owner.strong_count(), 1, "the queued worker owns the endpoint");
			resume.send(()).unwrap();
			blocker.await.unwrap();
			// One worker, so this job runs after the queued release.
			tokio::task::spawn_blocking(|| ()).await.unwrap();
			assert!(owner.upgrade().is_none());
			assert!(driver.has_transport("iroh").unwrap());
		});
	}

	#[tokio::test]
	async fn rejected_install_releases_the_endpoint_before_reporting_the_refusal() {
		let endpoint = Netlayer::new(Config::new(Reachability::Direct)).await.unwrap();
		let owner = Arc::downgrade(&endpoint.raw);
		let failure = endpoint
			.install_with(|_| Err(Error::from_code(sys::ERR_INVALID_ARGUMENT)))
			.await
			.unwrap_err();
		assert_eq!(failure.code(), sys::ERR_INVALID_ARGUMENT);
		assert!(failure.secondary_errors().is_empty());
		assert!(owner.upgrade().is_none());
	}

	#[tokio::test]
	async fn retirement_is_claimed_once_even_if_an_internal_arc_remains() {
		let endpoint = Netlayer::new(Config::new(Reachability::Direct)).await.unwrap();
		let owner = Arc::clone(&endpoint.raw);
		endpoint.release().await.unwrap();
		assert!(owner.released.load(Ordering::Acquire));
		assert_eq!(owner.release().await.unwrap_err().code(), sys::ERR_CLOSED);
	}

	#[test]
	fn only_an_unclaimed_release_error_reaches_the_journal() {
		let _serial = crate::RUNTIME_FAILURE_TEST_LOCK
			.lock()
			.unwrap_or_else(std::sync::PoisonError::into_inner);
		crate::take_runtime_failures();
		let error = Error::from_code(sys::ERR_IO);
		assert_eq!(ReleaseReport(Some(error.clone())).claim(), Err(error.clone()));
		drop(ReleaseReport(Some(error)));
		let reports = crate::take_runtime_failures();
		assert_eq!(reports.len(), 1);
		assert_eq!(reports[0].operation, "iroh-netlayer-finalize");
		assert_eq!(reports[0].primary_result, sys::ERR_IO);
	}
}
