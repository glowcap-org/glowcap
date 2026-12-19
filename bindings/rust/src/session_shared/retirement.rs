//! A channel's physical retirement precedes its Session release and belongs to
//! the Host's existing owned-task barrier. A cancelled observer cannot cancel it.
use super::*;

impl SessionShared {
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
			let outcome =
				crate::channel::catch_io_panic("channel close", std::future::poll_fn(|cx| close.poll_close(cx))).await;
			drop(close);
			owner.close_started.set(false);
			if let Err(error) = outcome {
				let error = io_err(error);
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
