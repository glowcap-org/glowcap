//! Loop and session close choreography over the FFI driver's authoritative
//! lifecycle and release barriers.

use super::*;

fn retain_release_failure(close_code: i32, release: Error) -> Error {
	match crate::host::close_result(close_code) {
		Ok(()) => release,
		Err(primary) => primary.with_secondary(release),
	}
}

impl LoopShared {
	pub(super) fn fail_close_or_record(&self, error: Error) {
		if let Some(host) = self.wrapper.borrow().as_ref().and_then(Weak::upgrade) {
			host.fail_close(error);
		} else {
			crate::record_runtime_failure(crate::FailureLayer::Driver, "driver-loop.close", error);
		}
	}

	pub(crate) fn request_session_close(
		self: &Rc<Self>,
		session: *mut ffi_host::GlowcapHostSession,
		pending: PendingWork,
	) -> Result<()> {
		if self.released.get() {
			return Ok(());
		}
		self.guard_handle()?;
		self.driver.begin_session_close(session, pending)?;
		self.note_step_activity();
		self.schedule_step()
	}

	pub(crate) fn request_close(self: &Rc<Self>, pending: PendingWork) -> Result<()> {
		if self.released.get() {
			return Ok(());
		}
		self.guard_handle()?;
		self.driver.begin_close(pending)?;
		self.note_step_activity();
		if let Some(host) = self.wrapper.borrow().as_ref().and_then(Weak::upgrade) {
			host.ffi_close_committed();
		}
		if !self.close_task_started.get() {
			// The close task sleeps until each pending-work deadline.
			runtime_driver("time", || drop(tokio::time::sleep(std::time::Duration::ZERO)))?;
			let loop_ = Rc::clone(self);
			if try_spawn_local_handle(async move { loop_.drive_close().await }).is_none() {
				return Err(Error::with_detail(
					sys::ERR_INTERNAL,
					"loop close requires a running LocalSet".into(),
				));
			}
			self.close_task_started.set(true);
		}
		Ok(())
	}

	async fn drive_close(self: Rc<Self>) {
		let close_code = loop {
			crate::finalizer::drain();
			let notified = self.step_activity();
			tokio::pin!(notified);
			notified.as_mut().enable();
			if let Err(error) = self.step_now() {
				self.fail_background(error);
				return;
			}
			#[cfg(feature = "loam")]
			let host = self.wrapper.borrow().as_ref().and_then(Weak::upgrade);
			#[cfg(feature = "loam")]
			if host.is_some_and(|host| host.progress_storage()) {
				continue;
			}
			match self.driver.lifecycle_state() {
				Ok((true, code)) => break code,
				Ok((false, _)) => match self.driver.step_wait() {
					Ok(Some(wait)) => {
						tokio::select! {
							() = notified.as_mut() => {}
							() = tokio::time::sleep(wait) => {}
						}
					}
					Ok(None) => notified.await,
					Err(error) => {
						self.fail_close_or_record(error);
						return;
					}
				},
				Err(error) => {
					self.fail_close_or_record(error);
					return;
				}
			}
		};

		if let Some(park) = self.park.borrow_mut().take() {
			park.abort();
		}
		debug_assert!(self.pending_dials.borrow().is_empty());
		debug_assert!(self.pending_listeners.borrow().is_empty());
		let host = self.wrapper.borrow().as_ref().and_then(Weak::upgrade);
		if let Some(host) = host {
			// Storage work still in flight retires and is advanced before its
			// attachment closes.
			#[cfg(feature = "loam")]
			host.settle_storage().await;
			#[cfg(feature = "loam")]
			if let Err(error) = host.loam.close() {
				self.fail_close_or_record(error);
				return;
			}
			host.retain_partner_aborts();
			match self.driver.release() {
				ReleaseOutcome::Consumed(Ok(())) => {
					self.released.set(true);
					host.finish_loop_teardown(close_code);
				}
				ReleaseOutcome::Consumed(Err(error)) => {
					self.released.set(true);
					host.finish_failed_loop_teardown(retain_release_failure(close_code, error));
				}
				ReleaseOutcome::Refused(error) => {
					self.defer_failed_release(host, retain_release_failure(close_code, error));
				}
			}
		} else {
			if let Err(error) = self.driver.release_or_defer() {
				self.fail_close_or_record(error);
				return;
			}
			self.released.set(true);
		}
		self.listeners.borrow_mut().clear();
		self.closing_listeners.borrow_mut().clear();
		self.accepts.borrow_mut().clear();
		self.unclaimed_sessions.borrow_mut().clear();
		self.accept_wake.notify_waiters();
	}

	/// Implicit cleanup starts the ordinary cancel barrier when possible. If
	/// task admission itself fails, ownership transfers to the recurring raw
	/// release owner and the initiating failure remains primary.
	pub(crate) fn close(self: &Rc<Self>) {
		if let Err(primary) = self.request_close(PendingWork::Cancel) {
			// No close task will run, so the park task ends here with the loop.
			if let Some(park) = self.park.borrow_mut().take() {
				park.abort();
			}
			let terminal = match self.driver.release_or_defer() {
				Ok(()) => primary,
				Err(cleanup) => primary.with_secondary(cleanup),
			};
			self.released.set(true);
			self.fail_close_or_record(terminal);
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	/// A loop dropped outside its `LocalSet` cannot spawn the close task, so it
	/// releases at once. Its park task must end there too. Left alive, it would
	/// find the loop released on its next poll and report that as a failure.
	#[test]
	fn a_loop_closed_outside_its_local_set_stops_its_park_task() {
		let runtime = tokio::runtime::Builder::new_current_thread()
			.enable_all()
			.build()
			.expect("current-thread runtime");
		let local = tokio::task::LocalSet::new();
		let lp = LoopShared::open(sys::DRIVER_DEFAULT_HANDSHAKE_MS, sys::DRIVER_DEFAULT_SETTLE_MS).unwrap();
		local.block_on(&runtime, async {
			lp.ensure_started().unwrap();
			tokio::task::yield_now().await;
		});

		lp.close();
		assert!(lp.released.get());
		local.block_on(&runtime, async {
			for _ in 0..4 {
				tokio::task::yield_now().await;
			}
		});
		assert!(
			lp.terminal_failure.borrow().is_none(),
			"the park task outlived its loop"
		);
	}

	#[test]
	fn close_timeout_remains_primary_when_driver_release_also_fails() {
		let release = Error::with_detail(sys::ERR_IO, "provider release failed".to_string());
		let terminal = retain_release_failure(sys::ERR_TIMEOUT, release.clone());
		assert_eq!(terminal.code(), sys::ERR_TIMEOUT);
		assert_eq!(terminal.message(), Some("finish close exhausted its grace period"));
		assert_eq!(terminal.secondary_errors(), &[release]);
	}
}
