//! Action-drain scheduling and terminal failure projection.

use super::*;

/// The drains that are scheduled and have not started, and what the last
/// one that failed left behind.
#[derive(Default)]
pub(crate) struct Kicks {
	actions: Cell<bool>,
	/// The retry of a failed drain waits for the tick. No other drain runs
	/// until then.
	retry: Cell<bool>,
	/// The Host's one clock for what waits on memory or room is running.
	pub(crate) tick: Cell<bool>,
	/// Told at each tick. A session waits here to ask again for what the Host
	/// had no memory for.
	ticked: Notify,
	/// Drains have failed since the last one that finished, and the Host's
	/// failure record names the first.
	failing: Cell<bool>,
	#[cfg(all(feature = "loam", not(target_arch = "wasm32")))]
	loam: Cell<bool>,
	/// Actions the next drain runs ahead of the Host's own.
	#[cfg(test)]
	pub(crate) planted: RefCell<Vec<crate::action::Parked>>,
	/// The Host has no memory to hand out an action.
	#[cfg(test)]
	pub(crate) starved: Cell<bool>,
	/// The Host has no memory to make a release.
	#[cfg(test)]
	pub(crate) release_starved: Cell<bool>,
}

/// What a kick did. A kick is a task on the caller's `LocalSet`, and outside
/// one there is nowhere to put it.
pub(crate) enum Kick {
	Scheduled,
	/// No `LocalSet` is running. Nothing queued was lost: the next kick that
	/// finds one takes all of it. The text says which progress was refused.
	Unscheduled(&'static str),
}

/// One scheduled drain, from its spawn until it starts. Dropping it lets
/// the next kick schedule its own, so a task that never ran holds none back.
/// It does not keep its Host alive.
struct Waiting {
	host: Weak<HostShared>,
	waiting: fn(&Kicks) -> &Cell<bool>,
}
impl Drop for Waiting {
	fn drop(&mut self) {
		if let Some(host) = self.host.upgrade() {
			(self.waiting)(&host.kicks).set(false);
		}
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

	/// Admit a verb that is about to queue work: schedule the drain that will
	/// carry it, before the verb commits. A refusal therefore means the verb
	/// queued nothing, and its caller may retry it. The drain is a task on
	/// this thread, so it starts only after the verb returns and takes what
	/// the verb queued, which is why the verb kicks once and never again.
	pub(crate) fn schedule_kick(self: &Rc<HostShared>) -> Result<()> {
		match self.kick()? {
			Kick::Scheduled => Ok(()),
			Kick::Unscheduled(refused) => Err(Error::with_detail(sys::ERR_INTERNAL, refused.to_string())),
		}
	}

	/// Schedule progress for work that is committed and has no caller to
	/// refuse: a destructor or finalizer effect, or a detached task's result.
	/// A kick that finds no `LocalSet` is no failure of that work, which stays
	/// queued for the next kick. An error from the Host itself is kept.
	pub(crate) fn kick_committed(self: &Rc<HostShared>) {
		if let Err(error) = self.kick() {
			self.record_background_failure(error);
		}
	}

	/// Kick the action drain: schedule it as its own task on the `LocalSet`.
	/// A drain takes everything queued when it starts, so a kick while one
	/// waits to start schedules nothing.
	fn kick(self: &Rc<HostShared>) -> Result<Kick> {
		// On a loop-adopted Host the driver loop is the one drain, so the kick
		// becomes a scheduled loop step: deferred, so a kick from inside a
		// turn steps only after the enclosing step unwinds.
		#[cfg(not(target_arch = "wasm32"))]
		if let Some(lp) = self.driver_loop() {
			#[cfg(feature = "loam")]
			if self.loam.pending()? {
				return self.schedule_loam_kick();
			}
			lp.guard_handle()?;
			return Ok(lp.try_schedule_step());
		}
		if inside_turn() || self.raw.get().is_null() {
			return Ok(Kick::Scheduled);
		}
		if self.closing() {
			// The close driver owns the drain while the barrier runs, so a
			// kick cannot spawn one; wake the driver instead, and the work
			// this verb queued drains in its next pass.
			self.note_close_activity();
			return Ok(Kick::Scheduled);
		}
		self.spawn_drain(
			|kicks| &kicks.actions,
			HostShared::fail_progress,
			"action progress requires a running LocalSet; queued work was not discarded",
		)
	}

	/// Settle the waiters of progress that failed with no caller to tell.
	fn fail_progress(&self, error: Error) {
		let detail = format!("action drain failed: {error}");
		self.fail_pending_vows(error.code(), &detail);
		self.record_background_failure(error);
	}

	/// Run the drain as its own task, unless one already waits to start.
	/// `failed` takes the storage failure the drain met.
	fn spawn_drain(
		self: &Rc<Self>,
		waiting: fn(&Kicks) -> &Cell<bool>,
		failed: fn(&HostShared, Error),
		refused: &'static str,
	) -> Result<Kick> {
		if waiting(&self.kicks).get() {
			return Ok(Kick::Scheduled);
		}
		let registration = self.start_owned_task()?;
		waiting(&self.kicks).set(true);
		let host = Rc::clone(self);
		let waits = Waiting {
			host: Rc::downgrade(self),
			waiting,
		};
		if !try_spawn_local(async move {
			let _registration = registration;
			drop(waits);
			if let Err(error) = host.kick_actions().await {
				failed(&host, error);
			}
		}) {
			return Ok(Kick::Unscheduled(refused));
		}
		Ok(Kick::Scheduled)
	}

	#[cfg(all(feature = "loam", not(target_arch = "wasm32")))]
	fn schedule_loam_kick(self: &Rc<Self>) -> Result<Kick> {
		if self.closing() {
			self.note_close_activity();
			return Ok(Kick::Scheduled);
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
	/// frame asks for starts. Any other Host takes the ordinary kick. The
	/// served session's work is committed, so `kick_committed` owns what a
	/// kick that schedules nothing means.
	#[cfg(not(target_arch = "wasm32"))]
	pub(crate) fn schedule_served_kick(self: &Rc<HostShared>) {
		#[cfg(feature = "loam")]
		if self.loam.attached() {
			if let Err(error) = self.schedule_loam_kick() {
				self.record_background_failure(error);
			}
			return;
		}
		self.kick_committed();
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

	/// Advance storage alone while the drain cannot run. A failed drain holds
	/// no storage work back.
	fn settle_persistence(&self) -> Result<()> {
		while self.progress_persistence()? {
			self.note_close_activity();
		}
		Ok(())
	}

	/// Drain the actions for a caller that waits on the Host's own progress. A
	/// failure that a detached task retained is its answer. A failed drain is
	/// not, because the Host repeats it.
	pub(crate) async fn kick_actions(self: &Rc<HostShared>) -> Result<()> {
		if inside_turn() || self.raw.get().is_null() {
			return Ok(());
		}
		crate::finalizer::drain();
		if let Some(failure) = self.take_background_failure() {
			return Err(failure);
		}
		self.drain().await.map(|_| ())
	}

	/// Drain the actions for a session. Returns whether the drain finished. A
	/// failure of the Host's storage is no session's, so it goes to the Host's
	/// own observers.
	pub(crate) async fn drain_for_session(self: &Rc<HostShared>) -> bool {
		self.drain().await.unwrap_or_else(|error| {
			self.record_background_failure(error);
			!self.kicks.failing.get()
		})
	}

	/// Wait until a drain finishes. The Host repeats a failed one, and each
	/// retry wakes this waiter.
	pub(crate) async fn drained(self: &Rc<HostShared>) {
		loop {
			let activity = self.close_activity();
			tokio::pin!(activity);
			activity.as_mut().enable();
			if self.drain_for_session().await {
				return;
			}
			activity.await;
		}
	}

	/// Every action drain of this Host. Returns whether it finished.
	///
	/// A drain that fails loses no action and is the Host's failure, never the
	/// caller's. The Host records the first, then makes one try each
	/// `HOST_MEMORY_RETRY_MS` until one finishes, and a drain asked for in
	/// between returns `false` at once. A session that ended while its CLOSE
	/// cannot be delivered is bounded here too.
	///
	/// Fails only with an error of the Host's storage, or with the driver
	/// loop's own on a Host it owns. The driver retries its own drains.
	pub(crate) async fn drain(self: &Rc<HostShared>) -> Result<bool> {
		if inside_turn() || self.raw.get().is_null() {
			return Ok(true);
		}
		crate::finalizer::drain();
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
				return Ok(true);
			}
		}
		if self.kicks.retry.get() {
			return self.settle_persistence().map(|()| false);
		}
		let (drained, stored) = self.drain_actions().await;
		match drained {
			Ok(()) => {
				self.kicks.failing.set(false);
			}
			Err(error) => {
				self.retry_drain(&error);
				let sessions: Vec<_> = self.sessions.borrow().values().cloned().collect();
				for session in sessions {
					session.bound_undelivered_close();
				}
			}
		}
		stored.map(|()| !self.kicks.failing.get())
	}

	/// Record a failure no caller owns where `Host::take_failures` lists it.
	pub(crate) fn report_host_failure(&self, operation: &'static str, error: &Error) {
		self.context.report_failure(
			crate::FailureLayer::Binding,
			crate::FailureScope::Host,
			self.diagnostic_id,
			0,
			operation,
			error,
		);
	}

	/// Take a failed drain as the Host's own failure and schedule its retry.
	fn retry_drain(self: &Rc<Self>, error: &Error) {
		if !self.kicks.failing.replace(true) {
			self.report_host_failure("host.drain", error);
		}
		self.kicks.retry.set(true);
		self.start_tick();
	}

	/// Look again after `HOST_MEMORY_RETRY_MS` at what waits on memory or room:
	/// a failed drain, the releases the Host had no room to make, and the sessions
	/// in [`HostShared::next_tick`]. Each is its own job, and only the first
	/// pauses the drains. A tick that leaves either
	/// waiting starts the next.
	pub(crate) fn start_tick(self: &Rc<Self>) {
		if self.kicks.tick.replace(true) {
			return;
		}
		let cells: [fn(&Kicks) -> &Cell<bool>; 2] = [|kicks| &kicks.tick, |kicks| &kicks.retry];
		let waits = cells.map(|waiting| Waiting {
			host: Rc::downgrade(self),
			waiting,
		});
		// Without a LocalSet the task is dropped, and the next kick drains.
		try_spawn_local(async move {
			crate::execution::sleep(Duration::from_millis(sys::HOST_MEMORY_RETRY_MS as u64)).await;
			let Some(host) = waits[0].host.upgrade() else { return };
			let drain_failed = host.kicks.retry.get();
			drop(waits);
			host.kicks.ticked.notify_waiters();
			if !drain_failed {
				if crate::gc::release_parked(&host) {
					host.kick_committed();
				}
				return;
			}
			let retried = match host.start_owned_task() {
				// Host teardown waits for the try, and never for the wait before it.
				Ok(_registration) => host.drain().await.map(|_| ()),
				Err(error) => Err(error),
			};
			if let Err(error) = retried {
				host.fail_progress(error);
			}
			// Whoever a drain turned away since the failure asks again.
			host.note_close_activity();
		});
	}

	/// Wait for the next tick, and start it when none is running.
	pub(crate) async fn next_tick(self: &Rc<Self>) {
		let ticked = self.kicks.ticked.notified();
		tokio::pin!(ticked);
		ticked.as_mut().enable();
		self.start_tick();
		if self.kicks.tick.get() {
			ticked.await;
		} else {
			// No `LocalSet` can run the tick, so this caller waits alone.
			crate::execution::sleep(Duration::from_millis(sys::HOST_MEMORY_RETRY_MS as u64)).await;
		}
	}

	/// Run the shared C action drain, then honor each parked arm. Overlapping
	/// drains are allowed: a dial's connector drains during its own handshake.
	/// Arms are parked under `glowcap_host_pump_drain` (sync hooks only) and
	/// awaited after the C loop returns, so overlapping kickers never await
	/// inside the C callback. Re-parks until empty: a NEED_GIFT_ID's
	/// `provide_gift_id` can queue FLUSH legs after the C drain returns.
	///
	/// Returns the drain's own result, and beside it the storage's.
	async fn drain_actions(self: &Rc<HostShared>) -> (Result<()>, Result<()>) {
		crate::gc::release_parked(self);
		loop {
			if self.raw.get().is_null() {
				return (Ok(()), Ok(()));
			}
			// The FFI drain resumes queued Host work, and before a FLUSH the
			// input its session held. Both may synchronously invoke a behavior.
			let (actions, drained) = crate::action::park(self);
			let mut released = crate::finalizer::drain();
			let (yielded, drained) = match drained {
				Ok(yielded) => (yielded, Ok(())),
				Err(error) => (false, Err(error)),
			};
			let (persistence_progress, stored) = match self.progress_persistence() {
				Ok(progressed) => (progressed, Ok(())),
				Err(error) => (false, Err(error)),
			};
			released |= crate::finalizer::drain();
			// A behavior the park ran may have dropped a session, a reference
			// or a resolver. Releasing one can queue output, so the drain takes
			// another look after it.
			released |= crate::gc::release_parked(self);
			if actions.is_empty() && !yielded && !persistence_progress && !released && drained.is_ok() && stored.is_ok()
			{
				return (Ok(()), Ok(()));
			}
			// The Host handed these actions out and keeps no copy, so they run
			// even when the drain that parked them failed.
			for action in actions {
				// The pop consumed this action, so no drain runs it again. The
				// actions behind it belong to other, live sessions. A session's
				// own I/O failure never reaches here.
				if let Err(error) = crate::action::run(self, action).await {
					self.report_host_failure("host.action", &error);
				}
			}
			// This pass did work that can advance close-relevant state; wake
			// any parked close driver so it re-checks progress. An idle pass
			// returns above without signaling, which keeps two parked close
			// drivers from waking each other in an endless idle exchange.
			self.note_close_activity();
			if drained.is_err() || stored.is_err() {
				return (drained, stored);
			}
			if yielded {
				tokio::task::coop::consume_budget().await;
			}
		}
	}
}
