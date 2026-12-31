//! Action-drain scheduling and terminal failure projection.

use super::*;
use tokio::sync::watch;

/// The drains that are scheduled and have not started, and what the last
/// one that failed left behind.
#[derive(Default)]
pub(crate) struct Kicks {
	actions: Cell<bool>,
	/// The retry of a failed drain waits for the tick. No other drain runs
	/// until then.
	retry: Cell<bool>,
	/// The fixed retry interval is running.
	pub(crate) tick: Cell<bool>,
	/// The core's next reading can fall between retries. Dropping the
	/// sender cancels the wait, including on driver transfer and teardown.
	memory_due: RefCell<Option<watch::Sender<i64>>>,
	/// The Host's storage has failed to advance since it last could, or a kick
	/// was refused, and the Host's failure record names the first.
	stalled: Cell<bool>,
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

/// The Host's clock, for as long as its task runs. A task dropped with its
/// `LocalSet` wakes whoever waits on the clock, and they start it again.
struct Tick {
	host: Weak<HostShared>,
	fired: bool,
}
impl Tick {
	/// End the wait. Returns the Host and whether its drain waits for this
	/// tick, unless the Host is gone.
	fn fire(&mut self) -> Option<(Rc<HostShared>, bool)> {
		self.fired = true;
		let host = self.host.upgrade()?;
		host.kicks.tick.set(false);
		let retry = host.kicks.retry.replace(false);
		host.kicks.ticked.notify_waiters();
		Some((host, retry))
	}
}
impl Drop for Tick {
	fn drop(&mut self) {
		let Some(host) = self.host.upgrade() else { return };
		if !self.fired {
			// A task that was refused never started the clock.
			if !host.kicks.tick.get() {
				return;
			}
			self.fire();
		}
		// Whoever a drain turned away asks again.
		host.note_close_activity();
	}
}

impl HostShared {
	/// Record that a channel failed to close. A Host close that was waiting for
	/// it returns the failure once everything is released. Before that, the Host
	/// lists it, and its later close is clean.
	pub(crate) fn record_retirement_failure(&self, error: Error) {
		if !self.closing() {
			self.report_host_failure("channel.close", &error);
			return;
		}
		let mut retained = self.retirement_failure.borrow_mut();
		*retained = Some(match retained.take() {
			Some(primary) => primary.with_secondary(error),
			None => error,
		});
		drop(retained);
		self.note_close_activity();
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
	/// queued for the next kick. The Host repeats a kick it refused itself.
	pub(crate) fn kick_committed(self: &Rc<HostShared>) {
		if let Err(error) = self.kick() {
			self.stall(&error);
		}
	}

	/// Take progress that no caller owns, and that failed, as the Host's own
	/// failure. The Host lists the first and tries again at each tick. It fails
	/// no waiter, because one attachment's storage can fail alone.
	fn stall(self: &Rc<Self>, error: &Error) {
		// A driver loop that failed has already told every waiter and the close.
		#[cfg(not(target_arch = "wasm32"))]
		if self.driver_loop().is_some_and(|lp| lp.guard_handle().is_err()) {
			return;
		}
		if !self.kicks.stalled.replace(true) {
			self.report_host_failure("host.drain", error);
		}
		self.start_tick();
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
			if self.storage_pending() {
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
			"action progress requires a running LocalSet; queued work was not discarded",
		)
	}

	/// Run the drain as its own task, unless one already waits to start.
	fn spawn_drain(self: &Rc<Self>, waiting: fn(&Kicks) -> &Cell<bool>, refused: &'static str) -> Result<Kick> {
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
			host.drive().await;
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
		self.spawn_drain(|kicks| &kicks.loam, "Loam progress requires a running LocalSet")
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
				self.stall(&error);
			}
			return;
		}
		self.kick_committed();
	}

	/// Advance the storage of every attachment. Returns whether any advanced.
	/// One that fails holds back no other, and `stall` repeats it.
	pub(crate) fn progress_storage(self: &Rc<Self>) -> bool {
		#[cfg(feature = "loam")]
		{
			let mut failed = false;
			let progressed = self.loam.progress(|error| {
				failed = true;
				self.stall(&error);
			});
			if !failed {
				self.kicks.stalled.set(false);
			}
			progressed
		}
		#[cfg(not(feature = "loam"))]
		{
			self.kicks.stalled.set(false);
			false
		}
	}

	/// Whether storage has work to advance.
	#[cfg(all(feature = "loam", not(target_arch = "wasm32")))]
	pub(crate) fn storage_pending(self: &Rc<Self>) -> bool {
		self.loam.pending().unwrap_or_else(|error| {
			self.stall(&error);
			false
		})
	}

	/// Advance storage alone while the drain cannot run. A failed drain holds
	/// no storage work back.
	fn settle_persistence(self: &Rc<Self>) {
		while self.progress_storage() {
			self.note_close_activity();
		}
	}

	/// Run storage to a fixpoint for a close driver that no longer drains: join
	/// every work in flight and advance what its completion enabled, until a
	/// pass starts nothing.
	#[cfg(feature = "loam")]
	pub(crate) async fn settle_storage(self: &Rc<Self>) {
		if let Err(error) = self.loam.stop_collecting() {
			self.report_host_failure("host.storage", &error);
		}
		loop {
			self.loam.join_progress().await;
			if !self.progress_storage() && !self.loam.working() {
				return;
			}
		}
	}

	/// Drain the actions for a caller that no failure of the Host belongs to.
	/// Returns whether the drain finished.
	pub(crate) async fn drive(self: &Rc<HostShared>) -> bool {
		// A driver loop that fails has told every waiter and the Host's close,
		// and nothing drains after it.
		self.drain().await.unwrap_or(true)
	}

	/// Wait until a drain finishes. The Host repeats a failed one, and each
	/// retry wakes this waiter.
	pub(crate) async fn drained(self: &Rc<HostShared>) {
		loop {
			let activity = self.close_activity();
			tokio::pin!(activity);
			activity.as_mut().enable();
			if self.drive().await {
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
	/// Fails only on a Host that a driver loop owns, with the error that ended
	/// the loop. The driver retries its own drains.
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
				if self.progress_storage() {
					self.note_close_activity();
					continue;
				}
				return Ok(true);
			}
		}
		if self.kicks.retry.get() {
			self.settle_persistence();
			// A successful feed may have left input with the Host while
			// the action queue is still waiting for its next try.
			self.measure_memory_wait();
			return Ok(false);
		}
		self.drain_actions().await;
		self.measure_memory_wait();
		Ok(!self.kicks.failing.get())
	}

	/// Give the Host the time, as `glowcap_host_memory_progress` asks, so it
	/// can end a session when input has stayed refused for memory as long as
	/// it waits. Only the retry tick can resume a failed drain.
	pub(crate) fn measure_memory_wait(self: &Rc<Self>) {
		if self.memory_drain_due() && !self.kicks.retry.get() {
			self.kick_committed();
		}
	}

	fn memory_drain_due(self: &Rc<Self>) -> bool {
		if self.raw.get().is_null() {
			return false;
		}
		// A driver loop owns the clock after adoption. A patience change
		// can shorten the wait that its park task already read.
		#[cfg(not(target_arch = "wasm32"))]
		if let Some(driver) = self.driver_loop() {
			driver.note_step_activity();
			return false;
		}
		let now = monotonic_ms();
		let mut wait_ms: i64 = -1;
		// SAFETY: `self.raw()` is this `HostShared`'s handle from `glowcap_host_new_in`, checked non-null above and
		// cleared only by teardown on this thread; `wait_ms` is a local out-parameter the callee writes.
		let rc = unsafe { ffi::glowcap_host_memory_progress(self.raw(), now, &mut wait_ms) };
		if let Err(error) = check_host(rc) {
			self.stop_memory_clock();
			self.report_host_failure("host.memory", &error);
			return false;
		}
		if wait_ms <= 0 {
			self.stop_memory_clock();
			return wait_ms == 0;
		}
		self.wake_for_memory_at(now.saturating_add(wait_ms));
		false
	}

	pub(super) fn stop_memory_clock(&self) {
		self.kicks.memory_due.take();
	}

	fn wake_for_memory_at(self: &Rc<Self>, due: i64) {
		// A busy Host reports the same deadline after many drains. Only
		// wake its task when that deadline moves. A dropped LocalSet has
		// closed its receiver, so the next reading starts a new task.
		if let Some(clock) = self.kicks.memory_due.borrow().as_ref()
			&& !clock.is_closed()
		{
			clock.send_if_modified(|deadline| std::mem::replace(deadline, due) != due);
			return;
		}
		let (clock, mut deadline) = watch::channel(due);
		let host = Rc::downgrade(self);
		if try_spawn_local(async move {
			loop {
				let remaining = u64::try_from(*deadline.borrow_and_update() - monotonic_ms()).unwrap_or_default();
				tokio::select! {
					biased;
					changed = deadline.changed() => if changed.is_err() { return; },
					() = crate::execution::sleep(Duration::from_millis(remaining)) => {
						let Some(host) = host.upgrade() else { return };
						host.measure_memory_wait();
					}
				}
			}
		}) {
			self.kicks.memory_due.replace(Some(clock));
		}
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
	/// a failed drain, storage that failed to advance, the releases the Host had
	/// no room to make, and the sessions in [`HostShared::next_tick`]. Each is
	/// its own job, and only the first pauses the drains. A tick that leaves any
	/// waiting starts the next.
	pub(crate) fn start_tick(self: &Rc<Self>) {
		if self.kicks.tick.get() {
			return;
		}
		let mut tick = Tick {
			host: Rc::downgrade(self),
			fired: false,
		};
		let started = try_spawn_local(async move {
			crate::execution::sleep(Duration::from_millis(sys::HOST_MEMORY_RETRY_MS as u64)).await;
			let Some((host, drain_failed)) = tick.fire() else {
				return;
			};
			if !drain_failed {
				if crate::gc::release_parked(&host) || host.kicks.stalled.get() {
					host.kick_committed();
				}
				return;
			}
			match host.start_owned_task() {
				// Host teardown waits for the try, and never for the wait before it.
				Ok(_registration) => {
					host.drive().await;
				}
				Err(error) => host.stall(&error),
			}
		});
		// Without a LocalSet the task is dropped, and the next kick drains.
		self.kicks.tick.set(started);
		if !started {
			self.kicks.retry.set(false);
		}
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
	async fn drain_actions(self: &Rc<HostShared>) {
		crate::gc::release_parked(self);
		// Another drain can fail while this one awaits an action or yield.
		while !self.kicks.retry.get() && !self.raw.get().is_null() {
			// The FFI drain resumes queued Host work, and before a FLUSH the
			// input its session held. Both may synchronously invoke a behavior.
			let (actions, drained) = crate::action::park(self);
			let mut released = crate::finalizer::drain();
			// Publish the retry before another task can pop, even when the
			// failed drain already handed out actions we still have to run.
			if let Err(error) = &drained {
				self.retry_drain(error);
			}
			let stored = self.progress_storage();
			released |= crate::finalizer::drain();
			// A behavior the park ran may have dropped a session, a reference
			// or a resolver. Releasing one can queue output, so the drain takes
			// another look after it.
			released |= crate::gc::release_parked(self);
			if actions.is_empty() && !stored && !released && matches!(drained, Ok(false)) {
				self.kicks.failing.set(false);
				return;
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
			let Ok(yielded) = drained else {
				let sessions: Vec<_> = self.sessions.borrow().values().cloned().collect();
				for session in sessions {
					session.bound_undelivered_close();
				}
				return;
			};
			if yielded {
				// Start the writer interval even if work stays queued. This
				// drain continues after the yield, so it needs no extra kick.
				self.memory_drain_due();
				// A FLUSH may have just woken a writer. A cooperative
				// budget check can complete without giving it a turn.
				crate::execution::yield_now().await;
			}
		}
	}
}
