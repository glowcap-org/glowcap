//! Browser jobs retain the attachment until IndexedDB physically retires.
use super::super::{AttachmentInner, check};
use super::{callback, retained, retained_on_host};
use crate::{Result, sys::loam as ffi};
use std::rc::Rc;

/// Constructed before relay admission, including when that task never runs.
/// Physical retirement parks only raw work. Host completion owns callbacks.
struct Custody {
	owner: Rc<AttachmentInner>,
	raw: *mut ffi::GlowcapLoamWork,
	started: bool,
	released: bool,
}
impl Drop for Custody {
	fn drop(&mut self) {
		if !self.released {
			if !self.started {
				// No transaction was submitted, so non-commit is established.
				if let Err(error) = check(unsafe { ffi::glowcap_loam_work_finish(self.raw, 1) }) {
					self.owner.host.report_host_failure("host.storage", &error);
				}
			}
			crate::finalizer::park_loam_work(Rc::clone(&self.owner), self.raw);
			self.owner.host.note_close_activity();
		}
		self.owner.work_retired();
	}
}

/// Start one storage work in an IndexedDB transaction as a Host-owned task.
/// The relay kicks the drain once the work retires.
pub(crate) fn start(owner: Rc<AttachmentInner>, raw: *mut ffi::GlowcapLoamWork) -> Result<()> {
	owner.work_started();
	let custody = Custody {
		owner: Rc::clone(&owner),
		raw,
		started: false,
		released: false,
	};
	let host = Rc::clone(&owner.host);
	super::super::spawn_work(&host, execute(owner, custody))
}

async fn execute(owner: Rc<AttachmentInner>, custody: Custody) -> Result<()> {
	let raw = custody.raw;
	retained_on_host(
		Rc::clone(&owner.host),
		async move {
			let (mut custody, kind, terminal) = retained(async move {
				let mut custody = custody;
				let mut kind = 0;
				check(unsafe { ffi::glowcap_loam_work_kind(raw, &mut kind) })?;
				custody.started = true;
				let terminal = owner
					.store
					.backend
					.transaction(kind == 1, move |plan| {
						Ok(unsafe { ffi::glowcap_loam_work_plan(raw, Some(callback), plan.context()) })
					})
					.await;
				check(unsafe { ffi::glowcap_loam_work_finish(raw, terminal.outcome) })?;
				if kind == 1 {
					let store = &owner.store;
					store
						.backend
						.measure_after_write(store.store, terminal.outcome == 3)
						.await;
				}
				Ok((custody, kind, terminal))
			})
			.await?;
			let mut completed = 0;
			let rc = unsafe { ffi::glowcap_loam_work_complete(raw, &mut completed) };
			// Snapshot the completion diagnostic before release or another task
			// clears its thread-local slot. Only owned errors cross the relay.
			let completion = check(rc);
			if completed != 0 {
				check(unsafe { ffi::glowcap_loam_work_release(raw) })?;
				custody.released = true;
			}
			if let Some(error) = terminal.failure {
				if rc == crate::sys::OK || (kind != 3 && rc == ffi::GLOWCAP_LOAM_ERR_RECOVERY_REQUIRED) {
					// Core completion has delivered refusal to the owning operation
					// or retained its recovery barrier. Preserve the physical cause
					// without turning one storage refusal into a Host-wide failure.
					crate::record_runtime_failure(crate::FailureLayer::Binding, "loam-browser.storage", error);
				} else {
					return Err(completion.expect_err("non-success completion").with_secondary(error));
				}
			}
			if rc == ffi::GLOWCAP_LOAM_ERR_RECOVERY_REQUIRED {
				Ok(())
			} else {
				completion
			}
		},
		None,
	)
	.await
}

pub(crate) fn finish_retired(owner: &Rc<AttachmentInner>, raw: *mut ffi::GlowcapLoamWork) -> bool {
	let mut completed = 0;
	let code = unsafe { ffi::glowcap_loam_work_complete(raw, &mut completed) };
	if completed == 0 {
		return false;
	}
	if code != crate::sys::OK
		&& code != ffi::GLOWCAP_LOAM_ERR_STALE_COMPLETION
		&& code != ffi::GLOWCAP_LOAM_ERR_RECOVERY_REQUIRED
		&& let Err(error) = check(code)
	{
		owner.host.report_host_failure("host.storage", &error);
	}
	if let Err(error) = check(unsafe { ffi::glowcap_loam_work_release(raw) }) {
		owner.report_work_refusal(&error);
		return false;
	}
	true
}
