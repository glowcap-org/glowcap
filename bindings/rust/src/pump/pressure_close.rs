//! TCP write-half shutdown after a flushed pressure abort. The serve task
//! returns its existing read half before this owner discards through EOF.
use crate::Result;
use crate::session_shared::{ChannelWire, SessionShared, io_err};
use crate::sys::host as ffi;
use std::rc::Rc;

/// Called only after a successful closing flush, while the session handle
/// remains live. Other transport and close paths have no additional await.
pub(super) fn wanted(shared: &SessionShared, channel: &ChannelWire) -> bool {
	if !channel.pressure_shutdown || shared.released.get() || channel.retiring.get() {
		return false;
	}
	// SAFETY: The writer owns the shared session, has just completed its closing
	// flush, and the guards above prove its C handle has not been released.
	unsafe { ffi::glowcap_host_session_pressure_abort_flushed(shared.ptr.get()) == 1 }
}

/// Retirement owns no separate task or deadline. Cancellation after shutdown
/// closes the transport too, so no half-closed channel is left unattended.
struct RetireOnDrop<'a>(Option<&'a Rc<SessionShared>>);

impl Drop for RetireOnDrop<'_> {
	fn drop(&mut self) {
		if let Some(shared) = self.0 {
			shared.close_transport();
		}
	}
}

pub(crate) async fn finish(shared: &Rc<SessionShared>, channel: &ChannelWire) -> Result<()> {
	// Only now can a parked read stop reporting failures against the last
	// write. Return its lease even if the peer sends nothing. This wake
	// precedes our own registration for transport retirement below.
	shared.closed.notify_waiters();
	let mut retire = RetireOnDrop(Some(shared));
	let drain = async {
		{
			let mut writer = channel.writer.lock().await;
			if let Some(writer) = writer.as_mut() {
				writer.finish_writes().await.map_err(io_err)?;
			} else {
				return Ok(());
			}
		}
		// A pending read belongs to the serve task until its lease drops.
		// Register before checking the slot so its return cannot be missed.
		let mut reader = loop {
			let returned = channel.outbound.progress.notified();
			tokio::pin!(returned);
			returned.as_mut().enable();
			if let Some(reader) = channel.reader.borrow_mut().take() {
				break reader;
			}
			returned.await;
		};
		loop {
			// An embedder can supply a reader that is always ready and never
			// spends Tokio's cooperative budget. Check the real deadline and
			// yield after every discarded chunk so it cannot monopolize close.
			if channel.outbound.close_time_left().is_zero() {
				return Err(shared
					.missed_close_deadline("the partner did not end its stream before the pressure close deadline"));
			}
			if reader.read().await.map_err(io_err)?.is_none() {
				return Ok(());
			}
			crate::execution::yield_now().await;
		}
	};
	let outcome = tokio::select! {
		biased;
		() = shared.closed.notified() => Ok(()),
		outcome = crate::execution::timeout(channel.outbound.close_time_left(), drain) => {
			outcome.unwrap_or_else(|_| Err(shared.missed_close_deadline("the partner did not end its stream before the pressure close deadline")))
		}
	};
	// The writer records a returned failure before releasing the session.
	// A dropped future instead keeps the guard armed and retires immediately.
	retire.0 = None;
	outcome
}
