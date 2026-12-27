//! Who waits on an iroh readiness loop, and how each record or the loop's end
//! reaches them. `reactor.rs` owns the endpoint and the task that calls this.

use super::*;

// One task drives each direction. Preserve a readiness edge that arrived
// before the task asked to park.
#[derive(Default)]
struct ConnSlot {
	key: usize,
	waiters: ReadyWakers,
	readable: bool,
	writable: bool,
}

type DialSender = oneshot::Sender<Result<ConnPtr>>;

#[derive(Debug, PartialEq, Eq)]
pub(super) enum DialError {
	Attempt(Error),
	/// The dispatcher owns the cause. Joining it retrieves that cause once.
	DispatcherStopped,
}

impl DialError {
	pub(super) fn with_teardown(self, dispatcher: Result<()>, release: Result<()>) -> Error {
		let primary = match self {
			Self::Attempt(error) => error.with_cleanup(dispatcher),
			Self::DispatcherStopped => dispatcher.err().unwrap_or_else(|| Error::from_code(sys::ERR_CLOSED)),
		};
		primary.with_cleanup(release)
	}
}

// connect_owned consumes the endpoint. Its private loop serves one dial
// and the stream it returns. The shared listener uses the native driver.
#[derive(Default)]
enum Phase {
	#[default]
	Idle,
	Dialing(DialSender),
	Connected(ConnSlot),
}

#[derive(Default)]
pub(super) struct LoopState {
	phase: Phase,
	/// The first dispatcher exit decides whether later operations see EOF or a fault.
	outcome: Option<Result<()>>,
}

/// Which half of a connection a caller is waiting on.
#[derive(Clone, Copy)]
pub(super) enum Side {
	Read,
	Write,
}

/// What a reader or writer does after the library reported it would block.
#[derive(Debug, PartialEq)]
pub(super) enum Gate {
	/// A readiness record arrived first: ask the library again.
	Probe,
	/// Nothing is recorded: the waker is stored for the next record.
	Park,
	/// Local teardown ended the connection.
	End,
	/// The dispatcher ended by itself, so no later record can arrive.
	Failed(Error),
}

impl LoopState {
	/// Decide a read or write the library said would block. A recorded edge is spent on one more probe before the
	/// loop's end counts, because the library returns buffered bytes ahead of its end of stream or its fault.
	pub(super) fn gate(&mut self, side: Side, waker: &Waker) -> Gate {
		let Phase::Connected(slot) = &mut self.phase else {
			return Gate::End;
		};
		let (ready, parked) = match side {
			Side::Read => (&mut slot.readable, &mut slot.waiters.read),
			Side::Write => (&mut slot.writable, &mut slot.waiters.write),
		};
		if std::mem::take(ready) {
			return Gate::Probe;
		}
		if let Some(outcome) = &self.outcome {
			return match outcome {
				Err(failure) => Gate::Failed(failure.clone()),
				Ok(()) => Gate::End,
			};
		}
		match parked {
			Some(previous) => previous.clone_from(waker),
			None => *parked = Some(waker.clone()),
		}
		Gate::Park
	}

	/// Track a dial, or refuse it once the dispatcher ended: nothing would
	/// deliver its result, so its future would never finish.
	pub(super) fn admit_dial(&mut self, sender: DialSender) -> std::result::Result<(), DialError> {
		if self.outcome.is_some() {
			return Err(DialError::DispatcherStopped);
		}
		if !matches!(self.phase, Phase::Idle) {
			return Err(DialError::Attempt(Error::from_code(sys::ERR_INTERNAL)));
		}
		self.phase = Phase::Dialing(sender);
		Ok(())
	}

	/// Install the connection before publishing it. The very next record
	/// in the same drain can be its first readiness edge.
	pub(super) fn finish_dial(&mut self, key: Option<usize>) -> Option<DialSender> {
		match std::mem::take(&mut self.phase) {
			Phase::Dialing(sender) => {
				if let Some(key) = key {
					self.phase = Phase::Connected(ConnSlot {
						key,
						..ConnSlot::default()
					});
				}
				Some(sender)
			}
			other => {
				self.phase = other;
				None
			}
		}
	}

	/// The first exit owns the result even if a later shutdown was orderly.
	pub(super) fn close_result(&self) -> Result<()> {
		self.outcome.clone().expect("dispatcher shutdown precedes join")
	}

	/// A close wakes both directions. The next probe distinguishes buffered
	/// data, a clean end and a fault. An accept has no connection waiter.
	pub(super) fn dispatch(&mut self, key: usize, events: u32) -> ReadyWakers {
		let mut wake = ReadyWakers::default();
		if events & GLOWCAP_IROH_EV_ACCEPT == 0
			&& let Phase::Connected(slot) = &mut self.phase
			&& slot.key == key
		{
			if events & (GLOWCAP_IROH_EV_READABLE | GLOWCAP_IROH_EV_CLOSED) != 0 {
				slot.readable = true;
				wake.read = slot.waiters.read.take();
			}
			if events & (GLOWCAP_IROH_EV_WRITABLE | GLOWCAP_IROH_EV_CLOSED) != 0 {
				slot.writable = true;
				wake.write = slot.waiters.write.take();
			}
		}
		wake
	}

	fn end(&mut self, outcome: Result<()>) -> (Option<DialSender>, ReadyWakers) {
		if self.outcome.is_some() {
			return Default::default();
		}
		self.outcome = Some(outcome);
		// Preserve any readiness edge for one last probe.
		match &mut self.phase {
			Phase::Connected(slot) => (None, std::mem::take(&mut slot.waiters)),
			_ => (self.finish_dial(None), ReadyWakers::default()),
		}
	}
}

pub(super) fn end_loop(state: &Mutex<LoopState>, outcome: Result<()>) {
	let (dial, wake) = lock_iroh(state, "iroh-loop-state-lock-poison").end(outcome);
	// Dropping the sender wakes a dial to read the cause and cancel its attempt.
	drop(dial);
	wake.wake_all();
}

/// Ends the loop when its dispatcher task ends. The task owns this guard, so a
/// panic or a runtime that cancels the task still wakes every waiter.
pub(super) struct DispatcherEnd {
	state: Arc<Mutex<LoopState>>,
	outcome: Option<Result<()>>,
}

impl DispatcherEnd {
	pub(super) fn new(state: Arc<Mutex<LoopState>>) -> Self {
		Self { state, outcome: None }
	}

	pub(super) fn finish(mut self, outcome: Result<()>) {
		self.outcome = Some(outcome);
	}
}

impl Drop for DispatcherEnd {
	fn drop(&mut self) {
		let outcome = self.outcome.take().unwrap_or_else(|| {
			Err(Error::with_detail(
				sys::ERR_INTERNAL,
				"the iroh readiness task ended before its loop was shut down".to_string(),
			))
		});
		end_loop(&self.state, outcome);
	}
}

pub(super) fn readiness_failure(error: io::Error) -> Error {
	Error::with_detail(sys::ERR_IO, format!("iroh readiness failed: {error}"))
}

#[derive(Default)]
pub(super) struct ReadyWakers {
	read: Option<Waker>,
	write: Option<Waker>,
}

impl ReadyWakers {
	pub(super) fn wake_all(self) {
		if let Some(read) = self.read {
			read.wake();
		}
		if let Some(write) = self.write {
			write.wake();
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use std::sync::Arc;
	use std::sync::atomic::{AtomicUsize, Ordering};
	use std::task::Wake;

	struct CountWake(Arc<AtomicUsize>);

	impl Wake for CountWake {
		fn wake(self: Arc<Self>) {
			self.0.fetch_add(1, Ordering::Relaxed);
		}
	}

	fn count_waker(count: &Arc<AtomicUsize>) -> Waker {
		Waker::from(Arc::new(CountWake(Arc::clone(count))))
	}

	fn dialing() -> (LoopState, oneshot::Receiver<Result<ConnPtr>>) {
		let mut state = LoopState::default();
		let (sender, receiver) = oneshot::channel();
		state.admit_dial(sender).unwrap();
		(state, receiver)
	}

	fn connected(key: usize) -> LoopState {
		let (mut state, _receiver) = dialing();
		state.finish_dial(Some(key)).expect("the admitted dial");
		state
	}

	#[test]
	fn a_stopped_dispatcher_refuses_late_dials_and_connections() {
		let (mut state, mut dial) = dialing();
		let (extra, _) = oneshot::channel();
		assert!(state.admit_dial(extra).is_err());
		drop(state.end(Ok(())));
		assert!(matches!(dial.try_recv(), Err(oneshot::error::TryRecvError::Closed)));
		let (sender, _) = oneshot::channel();
		assert_eq!(state.admit_dial(sender), Err(DialError::DispatcherStopped));
		assert!(state.finish_dial(Some(4)).is_none());
		assert_eq!(state.gate(Side::Read, Waker::noop()), Gate::End);
	}

	#[test]
	fn a_completion_keeps_the_next_edge_until_the_receiver_polls() {
		let mut state = connected(7);
		state.dispatch(7, GLOWCAP_IROH_EV_READABLE).wake_all();
		assert!(state.finish_dial(Some(8)).is_none());
		assert_eq!(state.gate(Side::Read, Waker::noop()), Gate::Probe);
		assert_eq!(state.gate(Side::Read, Waker::noop()), Gate::Park);
	}

	#[test]
	fn shutdown_wakes_read_and_write_waiters() {
		let count = Arc::new(AtomicUsize::new(0));
		let mut state = connected(7);
		assert_eq!(state.gate(Side::Read, &count_waker(&count)), Gate::Park);
		assert_eq!(state.gate(Side::Write, &count_waker(&count)), Gate::Park);
		let (_, wake) = state.end(Ok(()));
		assert_eq!(count.load(Ordering::Relaxed), 0);
		wake.wake_all();
		assert_eq!(count.load(Ordering::Relaxed), 2);
	}

	#[test]
	fn dispatch_wakes_read_and_write_waiters() {
		let count = Arc::new(AtomicUsize::new(0));
		let mut state = connected(9);
		assert_eq!(state.gate(Side::Read, &count_waker(&count)), Gate::Park);
		assert_eq!(state.gate(Side::Write, &count_waker(&count)), Gate::Park);

		state.dispatch(8, GLOWCAP_IROH_EV_CLOSED).wake_all();
		state.dispatch(9, GLOWCAP_IROH_EV_ACCEPT).wake_all();
		let wakers = state.dispatch(9, GLOWCAP_IROH_EV_READABLE | GLOWCAP_IROH_EV_WRITABLE);

		assert_eq!(count.load(Ordering::Relaxed), 0);
		let Phase::Connected(slot) = &state.phase else {
			panic!("missing connection")
		};
		assert!(slot.readable);
		assert!(slot.writable);
		assert!(slot.waiters.read.is_none());
		assert!(slot.waiters.write.is_none());

		wakers.wake_all();
		assert_eq!(count.load(Ordering::Relaxed), 2);
	}

	#[test]
	fn a_replaced_read_waiter_leaves_the_write_waiter_parked() {
		let mut state = connected(9);
		let old = Arc::new(AtomicUsize::new(0));
		let current = Arc::new(AtomicUsize::new(0));
		let waiter = count_waker(&old);
		for side in [Side::Read, Side::Write, Side::Read] {
			assert_eq!(state.gate(side, &waiter), Gate::Park);
		}
		assert_eq!(state.gate(Side::Read, &count_waker(&current)), Gate::Park);
		state.dispatch(9, GLOWCAP_IROH_EV_READABLE).wake_all();
		assert_eq!(current.load(Ordering::Relaxed), 1);
		assert_eq!(old.load(Ordering::Relaxed), 0);
		state.end(Ok(())).1.wake_all();
		assert_eq!(old.load(Ordering::Relaxed), 1);
		assert_eq!(current.load(Ordering::Relaxed), 1);
	}

	#[test]
	fn a_close_record_wakes_a_read_and_only_the_loops_end_ends_it() {
		let count = Arc::new(AtomicUsize::new(0));
		let waker = count_waker(&count);
		let mut state = connected(3);
		assert_eq!(state.gate(Side::Read, &waker), Gate::Park);

		// The final frame and the close can arrive as one record.
		let wakers = state.dispatch(3, GLOWCAP_IROH_EV_READABLE | GLOWCAP_IROH_EV_CLOSED);
		wakers.wake_all();
		assert_eq!(count.load(Ordering::Relaxed), 1);
		assert_eq!(state.gate(Side::Read, &waker), Gate::Probe);
		assert_eq!(state.gate(Side::Read, &waker), Gate::Park);

		drop(state.end(Ok(())));
		assert_eq!(state.gate(Side::Read, &waker), Gate::End);
		// The close edge was consumed only on the read half.
		assert_eq!(state.gate(Side::Write, &waker), Gate::Probe);
		assert_eq!(state.gate(Side::Write, &waker), Gate::End);
	}

	fn parked_reader() -> (Arc<Mutex<LoopState>>, Arc<AtomicUsize>) {
		let count = Arc::new(AtomicUsize::new(0));
		let mut state = connected(3);
		assert_eq!(state.gate(Side::Read, &count_waker(&count)), Gate::Park);
		(Arc::new(Mutex::new(state)), count)
	}

	#[test]
	fn dispatcher_failure_releases_a_pending_dial_with_its_cause() {
		let (state, mut dial) = dialing();
		let state = Arc::new(Mutex::new(state));
		let cause = readiness_failure(io::Error::other("the reactor is gone"));
		DispatcherEnd::new(Arc::clone(&state)).finish(Err(cause.clone()));
		assert!(matches!(dial.try_recv(), Err(oneshot::error::TryRecvError::Closed)));
		let release = Error::with_detail(sys::ERR_IO, "the endpoint release failed".to_string());
		let error =
			DialError::DispatcherStopped.with_teardown(state.lock().unwrap().close_result(), Err(release.clone()));
		assert_eq!(error, cause.with_secondary(release));
	}

	#[test]
	fn a_failed_dial_keeps_separate_dispatcher_and_release_failures() {
		let dial = Error::from_code(sys::ERR_INVALID_ARGUMENT);
		let dispatcher = readiness_failure(io::Error::other("the reactor is gone"));
		let release = Error::with_detail(sys::ERR_IO, "the endpoint release failed".to_string());
		let error = DialError::Attempt(dial.clone()).with_teardown(Err(dispatcher.clone()), Err(release.clone()));
		assert_eq!(error, dial.with_secondary(dispatcher).with_secondary(release));
	}

	#[test]
	fn a_readiness_failure_reaches_reads_writes_and_dials_with_its_cause() {
		let (state, count) = parked_reader();
		let cause = readiness_failure(io::Error::other("the reactor is gone"));
		DispatcherEnd::new(Arc::clone(&state)).finish(Err(cause.clone()));

		assert_eq!(count.load(Ordering::Relaxed), 1);
		// A shutdown after the failure keeps the cause.
		end_loop(&state, Ok(()));
		let mut state = state.lock().unwrap();
		assert_eq!(state.close_result(), Err(cause.clone()));
		let waker = count_waker(&count);
		assert_eq!(state.gate(Side::Read, &waker), Gate::Failed(cause.clone()));
		assert_eq!(state.gate(Side::Write, &waker), Gate::Failed(cause.clone()));
		let (sender, _receiver) = oneshot::channel();
		assert_eq!(state.admit_dial(sender), Err(DialError::DispatcherStopped));
	}

	#[tokio::test]
	async fn a_dispatcher_that_panics_or_is_cancelled_wakes_its_waiters() {
		for panics in [true, false] {
			let (state, count) = parked_reader();
			let end = DispatcherEnd::new(Arc::clone(&state));
			let task = tokio::spawn(async move {
				let _end = end;
				panic!("the dispatcher broke");
			});
			if !panics {
				// The test runtime has one thread, so the task has not been polled.
				task.abort();
			}
			assert_eq!(task.await.unwrap_err().is_panic(), panics);

			assert_eq!(count.load(Ordering::Relaxed), 1);
			let refused = state.lock().unwrap().close_result().unwrap_err();
			assert_eq!(refused.code(), sys::ERR_INTERNAL);
			let gate = state.lock().unwrap().gate(Side::Read, &count_waker(&count));
			assert_eq!(gate, Gate::Failed(refused));
		}
	}

	#[test]
	fn a_requested_shutdown_stays_an_end_when_its_task_is_aborted() {
		let (state, count) = parked_reader();
		let end = DispatcherEnd::new(Arc::clone(&state));
		end_loop(&state, Ok(()));
		drop(end);

		assert!(state.lock().unwrap().close_result().is_ok());
		let gate = state.lock().unwrap().gate(Side::Read, &count_waker(&count));
		assert_eq!(gate, Gate::End);
	}
}
