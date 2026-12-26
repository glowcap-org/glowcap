//! A channel's physical retirement precedes its Session release and belongs to
//! the Host's existing owned-task barrier. A cancelled observer cannot cancel it.
//! The session's close deadline ends one the channel never finishes.
use super::*;

impl SessionShared {
	/// Tell the Host this session's channel is gone, once, however the channel
	/// ended. The Host retires the session, breaks its pending calls, and
	/// judges whether that discarded input or output. The discard follows an
	/// earlier failure, or is the session's failure when there was none. The
	/// driver reports its own transports.
	///
	/// `failed_read` is the read that ended the channel. It is the session's
	/// failure, unless the application asked for the close and the Host
	/// discarded nothing.
	///
	/// Fails only when the Host refuses the report, as it does inside a
	/// callback. A refusal retires nothing, so the release waits and reports
	/// again.
	pub(crate) fn report_transport_closed(&self, failed_read: Option<Error>) -> Result<()> {
		let Some(channel) = self.channel() else { return Ok(()) };
		if channel.close_reported.get() || self.released.get() {
			return Ok(());
		}
		let message = b"connection closed";
		// SAFETY: `self.ptr` is this session's `GlowcapHostSession` handle, live because `released` is false just above,
		// with no await since. `message` is a `'static` byte string whose pointer and length stay live for the call.
		let reported = check_host(unsafe {
			ffi::glowcap_host_session_transport_closed(
				self.ptr.get(),
				message.as_ptr(),
				message.len(),
				channel.unwritten.get(),
			)
		});
		if let Err(error) = &reported
			&& error.code() == sys::ERR_INVALID_ARGUMENT
		{
			return reported;
		}
		channel.close_reported.set(true);
		let failed_read = failed_read.filter(|_| reported.is_err() || !self.closing());
		for error in failed_read.into_iter().chain(reported.err()) {
			self.record_wire_consequence(error);
		}
		Ok(())
	}

	pub(super) fn retire_channel(self: &Rc<Self>) -> Result<bool> {
		let Some(channel) = self.channel() else { return Ok(true) };
		if channel.close_started.get() {
			return Ok(false);
		}
		if channel.close.borrow().is_none() {
			return Ok(true);
		}
		let registration = self.host.start_owned_task()?;
		let shared = Rc::clone(self);
		let owner = Rc::clone(channel);
		// Take the resource inside the admitted task. If spawn is refused during
		// executor teardown, the Session/finalizer still retains its close owner.
		let task = crate::host::try_spawn_local_handle(async move {
			let _registration = registration;
			let mut close = owner.close.borrow_mut().take().expect("one channel close owner");
			let closing =
				crate::channel::catch_io_panic("channel close", std::future::poll_fn(|cx| close.poll_close(cx)));
			let outcome = match crate::execution::timeout(owner.outbound.close_time_left(), closing).await {
				Ok(closed) => closed.map_err(io_err),
				Err(_) => Err(Error::with_detail(
					sys::ERR_TIMEOUT,
					"the channel did not finish closing before its deadline".to_string(),
				)),
			};
			drop(close);
			owner.close_started.set(false);
			if let Err(error) = outcome {
				shared.record_wire_failure(error.clone());
				shared.host.record_retirement_failure(error);
			}
			shared.close_transport();
			shared.host.note_close_activity();
		});
		if task.is_none() {
			return Err(Error::with_detail(
				sys::ERR_INTERNAL,
				"channel retirement requires a running LocalSet".into(),
			));
		}
		channel.close_started.set(true);
		Ok(false)
	}
}
