//! Action-drain scheduling and terminal failure projection.

use super::*;

/// The drains that are scheduled and have not started.
#[derive(Default)]
pub(crate) struct Kicks {
	actions: Cell<bool>,
	#[cfg(all(feature = "loam", not(target_arch = "wasm32")))]
	loam: Cell<bool>,
}

/// One scheduled drain, from its spawn until it starts. Dropping it lets
/// the next kick schedule its own, so a task that never ran holds none back.
struct Waiting {
	host: Rc<HostShared>,
	waiting: fn(&Kicks) -> &Cell<bool>,
}
impl Drop for Waiting {
	fn drop(&mut self) {
		(self.waiting)(&self.host.kicks).set(false);
	}
}

impl HostShared {
	pub(crate) fn record_background_failure(&self, error: Error) {
		let mut retained = self.background_failure.borrow_mut();
		*retained = Some(match retained.take() {
			Some(primary) => primary.with_secondary(error),
			None => error,
		});
		self.note_close_activity();
	}

	/// Report the failure of one effect that has no caller left to take it.
	pub(crate) fn report_callerless_failure(&self, operation: &str, error: &Error) {
		self.context.report_failure(
			crate::FailureLayer::Binding,
			crate::FailureScope::Host,
			self.diagnostic_id,
			0,
			operation,
			error,
		);
	}

	pub(crate) fn record_retirement_failure(&self, error: Error) {
		let mut retained = self.retirement_failure.borrow_mut();
		*retained = Some(match retained.take() {
			Some(primary) => primary.with_secondary(error),
			None => error,
		});
		self.note_close_activity();
	}

	pub(crate) fn take_background_failure(&self) -> Option<Error> {
		self.background_failure.borrow_mut().take()
	}

	// ── The action drain (the one loop rule) ──────────────────────────────────

	/// Kick the action drain from a synchronous verb: schedule it as its own
	/// task on the `LocalSet`. A drain takes everything queued when it starts,
	/// so a kick while one waits to start schedules nothing.
	pub(crate) fn schedule_kick(self: &Rc<HostShared>) -> Result<()> {
		// On a loop-adopted Host the driver loop is the one drain, so the kick
		// becomes a scheduled loop step: deferred, so a kick from inside a
		// turn steps only after the enclosing step unwinds.
		#[cfg(not(target_arch = "wasm32"))]
		if let Some(lp) = self.driver_loop() {
			#[cfg(feature = "loam")]
			if self.loam.pending()? {
				return self.schedule_loam_kick();
			}
			lp.schedule_step()?;
			return lp.guard_handle();
		}
		if inside_turn() || self.raw.get().is_null() {
			return Ok(());
		}
		if self.closing() {
			// The close driver owns the drain while the barrier runs, so a
			// kick cannot spawn one; wake the driver instead, and the work
			// this verb queued drains in its next pass.
			self.note_close_activity();
			return Ok(());
		}
		self.spawn_drain(
			|kicks| &kicks.actions,
			|host, error| {
				let detail = format!("action drain failed: {error}");
				host.fail_pending_vows(error.code(), &detail);
				host.record_background_failure(error);
			},
			"action progress requires a running LocalSet; queued work was not discarded",
		)
	}

	/// Run the drain as its own task, unless one already waits to start.
	/// `failed` takes what the drain could not do.
	fn spawn_drain(
		self: &Rc<Self>,
		waiting: fn(&Kicks) -> &Cell<bool>,
		failed: fn(&HostShared, Error),
		refused: &str,
	) -> Result<()> {
		if waiting(&self.kicks).get() {
			return Ok(());
		}
		let registration = self.start_owned_task()?;
		waiting(&self.kicks).set(true);
		let waits = Waiting {
			host: Rc::clone(self),
			waiting,
		};
		if !try_spawn_local(async move {
			let _registration = registration;
			let host = Rc::clone(&waits.host);
			drop(waits);
			if let Err(error) = host.kick_actions().await {
				failed(&host, error);
			}
		}) {
			return Err(Error::with_detail(sys::ERR_INTERNAL, refused.to_string()));
		}
		Ok(())
	}

	#[cfg(all(feature = "loam", not(target_arch = "wasm32")))]
	fn schedule_loam_kick(self: &Rc<Self>) -> Result<()> {
		if self.closing() {
			self.note_close_activity();
			return Ok(());
		}
		self.spawn_drain(
			|kicks| &kicks.loam,
			HostShared::record_background_failure,
			"Loam progress requires a running LocalSet",
		)
	}

	/// Kick the drain after a loop-backed session is served. Input held for
	/// the serve reaches the core inside that call or in the prelude of the
	/// next step, and the step reports neither as work. A Host with a Loam
	/// attachment therefore runs the task that steps and then advances
	/// storage, whatever is pending at this call, so storage work a held
	/// frame asks for starts. Any other Host takes the ordinary kick. A
	/// kick that cannot be scheduled is recorded for the next verb head.
	#[cfg(not(target_arch = "wasm32"))]
	pub(crate) fn schedule_served_kick(self: &Rc<HostShared>) {
		#[cfg(feature = "loam")]
		let scheduled = if self.loam.attached() {
			self.schedule_loam_kick()
		} else {
			self.schedule_kick()
		};
		#[cfg(not(feature = "loam"))]
		let scheduled = self.schedule_kick();
		if let Err(error) = scheduled {
			self.record_background_failure(error);
		}
	}

	/// Schedule progress for work that is already committed: a destructor or
	/// finalizer effect, or a send the Host has queued. The work stays queued,
	/// and refused admission is retained for the next verb head. Returning it
	/// from the committing verb would invite a retry that sends twice.
	pub(crate) fn schedule_kick_or_record(self: &Rc<HostShared>) {
		if let Err(error) = self.schedule_kick() {
			self.record_background_failure(error);
		}
	}

	fn progress_persistence(&self) -> Result<bool> {
		#[cfg(feature = "loam")]
		{
			self.loam.progress()
		}
		#[cfg(not(feature = "loam"))]
		{
			Ok(false)
		}
	}

	/// Run the shared C action drain, then honor each parked arm. Reentrant on
	/// purpose, the async spelling of the Racket binding's reentrant host lock:
	/// the DIAL arm's dial executor establishes a whole new session *inside*
	/// an action, and that establish must itself drain (its start-session
	/// FLUSH): a single-flighted drain would await its own completion there.
	/// Arms are parked under `glowcap_host_pump_drain` (sync hooks only) and
	/// awaited after the C loop returns, so overlapping kickers never await
	/// inside the C callback. Re-parks until empty: a NEED_GIFT_ID's
	/// `provide_gift_id` can queue FLUSH legs after the C drain returns (same
	/// as Racket's `drain-host-actions!`). A no-op inside a hosted turn: the
	/// host refuses the driving verbs there, and everything the turn enqueued
	/// pumps when the enclosing feed unwinds into this same drain.
	pub(crate) async fn kick_actions(self: &Rc<HostShared>) -> Result<()> {
		if inside_turn() || self.raw.get().is_null() {
			return Ok(());
		}
		crate::finalizer::drain();
		crate::gc::drain(self)?;
		// The driver loop is the drain on a loop-adopted Host: one step flushes
		// what a verb queued and routes completions as loop events. No
		// `glowcap_host_pump_drain` may run beside it: the loop owns the queue.
		#[cfg(not(target_arch = "wasm32"))]
		if let Some(lp) = self.driver_loop() {
			loop {
				if let Err(error) = lp.step_now() {
					let surfaced = error.clone();
					lp.fail_background(error);
					return Err(surfaced);
				}
				if self.progress_persistence()? {
					self.note_close_activity();
					continue;
				}
				return Ok(());
			}
		}
		loop {
			if self.raw.get().is_null() {
				return Ok(());
			}
			// The FFI drain resumes queued Host work before its first
			// external action and may synchronously invoke a behavior.
			let actions = {
				let _deliver = crate::trampoline::DeliverGuard::enter_host(self);
				crate::action::park(self)
			};
			crate::finalizer::drain();
			let (parked, yielded) = actions?;
			let persistence_progress = self.progress_persistence();
			crate::finalizer::drain();
			let persistence_progress = persistence_progress?;
			if parked.is_empty() && !yielded && !persistence_progress {
				return Ok(());
			}
			let mut first_failure = None;
			for action in parked {
				// One failing action must not strand the rest of the drain: a
				// FLUSH to a session whose socket just died fails here while
				// the actions behind it belong to other, live sessions. The
				// failed session tears itself down through its own serve loop
				// (a DIAL failure is reported to the core inside the arm).
				if let Err(error) = crate::action::run(self, action).await
					&& first_failure.is_none()
				{
					first_failure = Some(error);
				}
			}
			// This pass did work that can advance close-relevant state; wake
			// any parked close driver so it re-checks progress. An idle pass
			// returns above without signaling, which keeps two parked close
			// drivers from waking each other in an endless idle exchange.
			self.note_close_activity();
			if let Some(error) = first_failure {
				return Err(error);
			}
			if yielded {
				tokio::task::coop::consume_budget().await;
			}
		}
	}
}
