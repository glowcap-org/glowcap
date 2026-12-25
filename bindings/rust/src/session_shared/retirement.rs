//! A channel's physical retirement precedes its Session release and belongs to
//! the Host's existing owned-task barrier. A cancelled observer cannot cancel it.
//! The session's close deadline ends one the channel never finishes.
use super::*;

impl SessionShared {
	/// Tell the Host this session's channel is gone, once, and record the
	/// failure the Host says the session ended with. The Host retires the
	/// session and breaks its pending calls. The driver reports its own
	/// transports.
	///
	/// `end` is a `TRANSPORT_*` constant, and `error` the transport's own error
	/// when it has one. After the report only a write still in flight can fail,
	/// and that failure is the session's.
	///
	/// Fails only when the Host refuses the report, as it does inside a
	/// callback. A refusal retires nothing, so the release waits and reports
	/// again.
	pub(crate) fn report_transport_closed(&self, end: u32, error: Option<Error>) -> Result<()> {
		let Some(channel) = self.channel() else { return Ok(()) };
		if channel.close_reported.get() || self.released.get() {
			if let Some(error) = error {
				self.record_wire_consequence(error);
			}
			return Ok(());
		}
		let message = b"connection closed";
		let mut outcome = sys::SESSION_END_CLEAN;
		// SAFETY: `self.ptr` is this session's `GlowcapHostSession` handle, live because `released` is false just above,
		// with no await since. `message` is a `'static` byte string whose pointer and length stay live for the call, and
		// `outcome` is a local out-parameter the callee writes.
		let reported = check_host(unsafe {
			ffi::glowcap_host_session_transport_closed(
				self.ptr.get(),
				message.as_ptr(),
				message.len(),
				end,
				channel.unwritten.get(),
				&mut outcome,
			)
		});
		if let Err(refused) = reported {
			// The next report has no error to give, so this one stands now.
			if let Some(error) = error {
				self.record_wire_consequence(error);
			}
			return Err(refused);
		}
		channel.close_reported.set(true);
		let (transport, session) = match outcome {
			sys::SESSION_END_CLEAN => (None, None),
			sys::SESSION_END_TRANSPORT => (error, None),
			sys::SESSION_END_TRANSPORT_DISCARDED => (error, Some(self.host_failure())),
			sys::SESSION_END_SESSION => {
				// After a refused feed this names the failure the feed already
				// recorded, and the first record stands.
				self.record_wire_failure(self.host_failure());
				(error, None)
			}
			other => (
				error,
				Some(Error::with_detail(
					sys::ERR_INTERNAL,
					format!("glowcap ABI returned unknown session end {other}"),
				)),
			),
		};
		for failure in transport.into_iter().chain(session) {
			self.record_wire_consequence(failure);
		}
		Ok(())
	}

	/// End the session because output cannot be written, and close its transport.
	pub(crate) fn fail_write(self: &Rc<Self>, error: Error) {
		// A refused report has recorded `error`, and the release reports again.
		let _ = self.report_transport_closed(sys::TRANSPORT_WRITE_FAILED, Some(error));
		self.close_transport();
	}

	/// The failure the Host recorded for this session, as an error.
	pub(crate) fn host_failure(&self) -> Error {
		match crate::pump::last_abort(self) {
			Ok(Some(abort)) => {
				Error::with_detail(sys::ERR_SESSION, format!("host: {}", abort.error_name)).with_abort(Some(abort))
			}
			Ok(None) => Error::with_detail(sys::ERR_INTERNAL, "the Host named no session failure".to_string()),
			Err(error) => error,
		}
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
