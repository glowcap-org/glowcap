//! TCP write-half shutdown after a flushed pressure abort. The serve task
//! returns its existing read half before this owner discards through EOF.
use crate::Result;
use crate::channel::Reader;
use crate::session_shared::{ChannelWire, SessionShared, io_err};
use crate::sys::host as ffi;
use std::{io, rc::Rc};

/// Return the one read half on exit or cancellation. In particular a CLOSE
/// lets the writer claim it after the serve task stops polling it.
pub(super) struct ReaderLease<'a> {
	reader: Option<Reader>,
	channel: &'a ChannelWire,
}
impl<'a> ReaderLease<'a> {
	pub(super) fn new(reader: Reader, channel: &'a ChannelWire) -> Self {
		Self {
			reader: Some(reader),
			channel,
		}
	}
	pub(super) async fn read(&mut self) -> io::Result<Option<&[u8]>> {
		match self.reader.as_mut() {
			Some(reader) => reader.read().await,
			None => Err(io::Error::other("the channel's read lease has ended")),
		}
	}
}
impl Drop for ReaderLease<'_> {
	fn drop(&mut self) {
		if !self.channel.retiring.get() {
			*self.channel.reader.borrow_mut() = self.reader.take();
			self.channel.outbound.progress.notify_waiters();
		}
	}
}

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
struct Retire {
	shared: Rc<SessionShared>,
	armed: bool,
}
impl Drop for Retire {
	fn drop(&mut self) {
		if self.armed {
			self.shared.close_transport();
		}
	}
}

pub(crate) async fn finish(shared: &Rc<SessionShared>, channel: &ChannelWire) -> Result<()> {
	let mut retire = Retire {
		shared: Rc::clone(shared),
		armed: true,
	};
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
	retire.armed = false;
	outcome
}
