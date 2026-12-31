//! A physical batch outlives a cancelled observer. Only the observer can
//! consume the receipt, and only the physical owner can retire the batch.
use super::{Cell, Rc, Result, StoreInner, callback, check, ffi, invalid};

#[derive(Default)]
pub(in crate::loam) struct Batches {
	active: Cell<bool>,
	changed: tokio::sync::Notify,
	observed: Cell<bool>,
	pub(super) outcome: Cell<Option<Result<()>>>,
}

impl StoreInner {
	pub(in crate::loam) fn observe_creation(&self) -> Result<Observer<'_>> {
		if self.batches.observed.replace(true) {
			return Err(invalid("a creation result already has an observer"));
		}
		Ok(Observer(self))
	}
}

pub(in crate::loam) struct Observer<'a>(&'a StoreInner);
impl Observer<'_> {
	pub(in crate::loam) fn consume(self) {
		self.0.batches.outcome.set(None);
		self.0.pending_creation.borrow_mut().take();
	}
}
impl Drop for Observer<'_> {
	fn drop(&mut self) {
		self.0.batches.observed.set(false);
	}
}

/// Creation, recovery and collection finish whichever batch is open.
/// Close joins the same queue through the final quota measurement.
pub(in crate::loam) struct Batch(pub(super) Rc<StoreInner>);
impl Batch {
	pub(in crate::loam) async fn claim(inner: &Rc<StoreInner>) -> Self {
		let batches = &inner.batches;
		while batches.active.get() {
			batches.changed.notified().await;
		}
		batches.active.set(true);
		Self(Rc::clone(inner))
	}
	pub(in crate::loam) async fn startup(self, recovery: bool) -> Result<()> {
		let inner = &self.0;
		let store = inner.store;
		let terminal = inner
			.backend
			.transaction(!recovery, move |plan| {
				Ok(unsafe { ffi::glowcap_loam_store_plan(store, u32::from(recovery), Some(callback), plan.context()) })
			})
			.await;
		let mut rc = unsafe { ffi::glowcap_loam_store_finish(store, u32::from(recovery), terminal.outcome) };
		if !recovery && matches!(terminal.outcome, 1 | 3) && rc == ffi::GLOWCAP_LOAM_ERR_STALE_COMPLETION {
			// The database refused before evaluation prepared a write. Retire
			// the still-unsubmitted staging through its ordinary abort boundary.
			check(unsafe { ffi::glowcap_loam_store_abort(store) })?;
			rc = ffi::GLOWCAP_LOAM_ERR_UNCHANGED;
		}
		// The next storage call can replace the diagnostic slot. Recovery
		// needs the same rollback cause even if the first observer cancels.
		let full = terminal.full();
		let result = match (check(rc), terminal.failure) {
			(Err(error), Some(physical)) => Err(error.with_secondary(physical)),
			(Ok(()), Some(error)) => Err(error),
			(completion, None) => completion,
		};
		if rc == crate::sys::OK {
			// A committed resource remains recoverable even if cleanup failed.
			inner.batches.outcome.set(Some(Ok(())));
		} else if rc == ffi::GLOWCAP_LOAM_ERR_UNCHANGED {
			inner.batches.outcome.set(Some(result.clone()));
		}
		if !recovery {
			inner.backend.measure_after_write(store, full).await;
		}
		result
	}
}
impl Drop for Batch {
	fn drop(&mut self) {
		self.0.batches.active.set(false);
		self.0.batches.changed.notify_waiters();
	}
}
