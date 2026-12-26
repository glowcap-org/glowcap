//! Who waits on an iroh readiness loop, and how each record or the loop's end
//! reaches them. `reactor.rs` owns the endpoint and the task that calls this.

use super::*;

// Per-connection readiness state. A loop connection is single-owner (one task
// drives it), so at most one task waits to read and one to write. `readable`
// and `writable` hold an edge that arrived before its waiter, so no wakeup is
// lost.
#[derive(Default)]
pub(super) struct ConnSlot {
	pub(super) read_waker: Option<Waker>,
	pub(super) write_waker: Option<Waker>,
	pub(super) readable: bool,
	pub(super) writable: bool,
}

#[derive(Default)]
pub(super) struct LoopState {
	pub(super) conns: HashMap<usize, ConnSlot>,
	pub(super) dials: HashMap<usize, oneshot::Sender<Result<ConnPtr>>>,
	/// The dispatcher ended, so no later event wakes a reader or a writer.
	pub(super) closed: bool,
	/// Why the dispatcher ended by itself. `None` while it runs and after a
	/// requested shutdown.
	failure: Option<Error>,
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
	pub(super) fn gate(&mut self, key: usize, side: Side, waker: &Waker) -> Gate {
		let Some(slot) = self.conns.get_mut(&key) else {
			return Gate::End;
		};
		let (ready, parked) = match side {
			Side::Read => (&mut slot.readable, &mut slot.read_waker),
			Side::Write => (&mut slot.writable, &mut slot.write_waker),
		};
		if std::mem::take(ready) {
			return Gate::Probe;
		}
		if self.closed {
			return match &self.failure {
				Some(failure) => Gate::Failed(failure.clone()),
				None => Gate::End,
			};
		}
		*parked = Some(waker.clone());
		Gate::Park
	}

	/// Track a connection.
	pub(super) fn admit_conn(&mut self, key: usize) {
		self.conns.insert(key, ConnSlot::default());
	}

	/// Track a dial, or refuse it once the dispatcher ended: nothing would
	/// deliver its result, so its future would never finish.
	pub(super) fn admit_dial(&mut self, request_id: usize, sender: oneshot::Sender<Result<ConnPtr>>) -> Result<()> {
		if self.closed {
			return Err(self.refusal());
		}
		self.dials.insert(request_id, sender);
		Ok(())
	}

	/// What a dial receives once the dispatcher ended.
	pub(super) fn refusal(&self) -> Error {
		self.failure
			.clone()
			.unwrap_or_else(|| Error::from_code(sys::ERR_CLOSED))
	}

	/// Close every connection and take every waiter. The first end decides the
	/// cause, so a requested shutdown stays clean when its task ends later.
	fn end(&mut self, failure: Option<Error>) -> EndedWaiters {
		if !self.closed {
			self.closed = true;
			self.failure = failure;
		}
		let mut wakers = Vec::new();
		for slot in self.conns.values_mut() {
			wakers.extend(slot.read_waker.take());
			wakers.extend(slot.write_waker.take());
		}
		EndedWaiters {
			wakers,
			dials: std::mem::take(&mut self.dials),
		}
	}
}

/// The waiters an ended loop owes a wake, settled after its lock is released.
struct EndedWaiters {
	wakers: Vec<Waker>,
	dials: HashMap<usize, oneshot::Sender<Result<ConnPtr>>>,
}

pub(super) fn end_loop(state: &Mutex<LoopState>, failure: Option<Error>) {
	let ended = lock_iroh(state, "iroh-loop-state-lock-poison").end(failure);
	// A dial reads a dropped sender as a loop that ended before the dial
	// finished. It takes `refusal` and cancels the dial still in flight.
	drop(ended.dials);
	for waker in ended.wakers {
		waker.wake();
	}
}

/// Ends the loop when its dispatcher task ends. The task owns this guard, so a
/// panic or a runtime that cancels the task still wakes every waiter.
pub(super) struct DispatcherEnd {
	state: Arc<Mutex<LoopState>>,
	failure: Option<Error>,
}

impl DispatcherEnd {
	pub(super) fn new(state: Arc<Mutex<LoopState>>) -> DispatcherEnd {
		DispatcherEnd {
			state,
			failure: Some(Error::with_detail(
				sys::ERR_INTERNAL,
				"the iroh readiness task ended before its loop was shut down".to_string(),
			)),
		}
	}

	/// Replace the assumed failure with how the dispatcher finished.
	pub(super) fn finish(mut self, outcome: Result<()>) {
		self.failure = outcome.err();
	}
}

impl Drop for DispatcherEnd {
	fn drop(&mut self) {
		end_loop(&self.state, self.failure.take());
	}
}

pub(super) fn readiness_failure(error: io::Error) -> Error {
	Error::with_detail(sys::ERR_IO, format!("iroh readiness failed: {error}"))
}

pub(super) fn remove_conn_wakers(st: &mut LoopState, key: usize) -> ReadyWakers {
	let mut wakers = ReadyWakers::default();
	if let Some(mut slot) = st.conns.remove(&key) {
		wakers.push(slot.read_waker.take());
		wakers.push(slot.write_waker.take());
	}
	wakers
}

// One drained record is coalesced by subject before Rust sees it, so it can
// wake one accept waiter or one connection's read/write pair.
#[derive(Default)]
pub(super) struct ReadyWakers([Option<Waker>; 2]);

impl ReadyWakers {
	fn push(&mut self, waker: Option<Waker>) {
		if let Some(waker) = waker {
			if self.0[0].is_none() {
				self.0[0] = Some(waker);
			} else {
				assert!(
					self.0[1].is_none(),
					"one iroh readiness record can wake at most two tasks"
				);
				self.0[1] = Some(waker);
			}
		}
	}

	pub(super) fn wake_all(self) {
		for waker in self.0.into_iter().flatten() {
			waker.wake();
		}
	}
}

// Route one readiness record to its waiter (collected, woken after the lock is
// released). An accept record carries a null connection. A close record only
// wakes both waiters: the library answers their next try with buffered bytes,
// a clean end, or the fault.
pub(super) fn dispatch(st: &mut LoopState, conn_key: usize, events: u32, wakers: &mut ReadyWakers) {
	if events & GLOWCAP_IROH_EV_ACCEPT != 0 {
		// The server's `accept` claims the connection, so no task waits on
		// this record.
		return;
	}
	if let Some(slot) = st.conns.get_mut(&conn_key) {
		if events & (GLOWCAP_IROH_EV_READABLE | GLOWCAP_IROH_EV_CLOSED) != 0 {
			slot.readable = true;
			wakers.push(slot.read_waker.take());
		}
		if events & (GLOWCAP_IROH_EV_WRITABLE | GLOWCAP_IROH_EV_CLOSED) != 0 {
			slot.writable = true;
			wakers.push(slot.write_waker.take());
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use std::sync::Arc;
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

	#[test]
	fn an_ended_dispatcher_refuses_dials_and_closes_new_connections() {
		let mut state = LoopState::default();
		let (sender, _receiver) = oneshot::channel();
		state
			.admit_dial(1, sender)
			.expect("a running dispatcher takes the dial");
		state.admit_conn(3);

		state.closed = true;
		let (sender, _receiver) = oneshot::channel();
		let refused = state
			.admit_dial(2, sender)
			.expect_err("no dispatcher is left to finish it");
		assert_eq!(refused.code(), sys::ERR_CLOSED);
		assert!(!state.dials.contains_key(&2));
		state.admit_conn(4);
		let waker = count_waker(&Arc::new(AtomicUsize::new(0)));
		assert_eq!(state.gate(4, Side::Read, &waker), Gate::End);
	}

	#[test]
	fn unregister_wakes_read_and_write_waiters() {
		let count = Arc::new(AtomicUsize::new(0));
		let mut state = LoopState::default();
		state.conns.insert(
			7,
			ConnSlot {
				read_waker: Some(count_waker(&count)),
				write_waker: Some(count_waker(&count)),
				..ConnSlot::default()
			},
		);

		remove_conn_wakers(&mut state, 7).wake_all();

		assert_eq!(count.load(Ordering::Relaxed), 2);
		assert!(!state.conns.contains_key(&7));
	}

	#[test]
	fn dispatch_wakes_read_and_write_waiters() {
		let count = Arc::new(AtomicUsize::new(0));
		let mut state = LoopState::default();
		state.conns.insert(
			9,
			ConnSlot {
				read_waker: Some(count_waker(&count)),
				write_waker: Some(count_waker(&count)),
				..ConnSlot::default()
			},
		);

		let mut wakers = ReadyWakers::default();
		dispatch(
			&mut state,
			9,
			GLOWCAP_IROH_EV_READABLE | GLOWCAP_IROH_EV_WRITABLE,
			&mut wakers,
		);

		assert_eq!(count.load(Ordering::Relaxed), 0);
		let slot = state.conns.get(&9).expect("registered conn");
		assert!(slot.readable);
		assert!(slot.writable);
		assert!(slot.read_waker.is_none());
		assert!(slot.write_waker.is_none());

		wakers.wake_all();
		assert_eq!(count.load(Ordering::Relaxed), 2);
	}

	#[test]
	fn a_close_record_wakes_a_read_and_only_the_loops_end_ends_it() {
		let count = Arc::new(AtomicUsize::new(0));
		let waker = count_waker(&count);
		let mut state = LoopState::default();
		state.conns.insert(3, ConnSlot::default());
		assert_eq!(state.gate(3, Side::Read, &waker), Gate::Park);

		// The final frame and the close can arrive as one record.
		let mut wakers = ReadyWakers::default();
		dispatch(
			&mut state,
			3,
			GLOWCAP_IROH_EV_READABLE | GLOWCAP_IROH_EV_CLOSED,
			&mut wakers,
		);
		wakers.wake_all();
		assert_eq!(count.load(Ordering::Relaxed), 1);
		assert_eq!(state.gate(3, Side::Read, &waker), Gate::Probe);
		assert_eq!(state.gate(3, Side::Read, &waker), Gate::Park);

		drop(state.end(None));
		assert_eq!(state.gate(3, Side::Read, &waker), Gate::End);
		assert_eq!(state.gate(4, Side::Read, &waker), Gate::End);
	}

	/// A loop with one parked reader and one pending dial.
	type Waiting = (
		Arc<Mutex<LoopState>>,
		Arc<AtomicUsize>,
		oneshot::Receiver<Result<ConnPtr>>,
	);

	fn waiting_loop() -> Waiting {
		let count = Arc::new(AtomicUsize::new(0));
		let mut state = LoopState::default();
		let (sender, receiver) = oneshot::channel();
		state.admit_dial(1, sender).unwrap();
		state.admit_conn(3);
		assert_eq!(state.gate(3, Side::Read, &count_waker(&count)), Gate::Park);
		(Arc::new(Mutex::new(state)), count, receiver)
	}

	#[test]
	fn a_readiness_failure_reaches_reads_writes_and_dials_with_its_cause() {
		let (state, count, mut dial) = waiting_loop();
		let cause = readiness_failure(io::Error::other("the reactor is gone"));
		DispatcherEnd::new(Arc::clone(&state)).finish(Err(cause.clone()));

		assert_eq!(count.load(Ordering::Relaxed), 1);
		assert!(matches!(dial.try_recv(), Err(oneshot::error::TryRecvError::Closed)));
		// A shutdown after the failure keeps the cause.
		end_loop(&state, None);
		let mut state = state.lock().unwrap();
		let waker = count_waker(&count);
		assert_eq!(state.gate(3, Side::Read, &waker), Gate::Failed(cause.clone()));
		assert_eq!(state.gate(3, Side::Write, &waker), Gate::Failed(cause.clone()));
		let (sender, _receiver) = oneshot::channel();
		assert_eq!(state.admit_dial(2, sender), Err(cause.clone()));
		state.admit_conn(4);
		assert_eq!(state.gate(4, Side::Read, &waker), Gate::Failed(cause));
	}

	#[tokio::test]
	async fn a_dispatcher_that_panics_or_is_cancelled_wakes_its_waiters() {
		for panics in [true, false] {
			let (state, count, mut dial) = waiting_loop();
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
			assert!(matches!(dial.try_recv(), Err(oneshot::error::TryRecvError::Closed)));
			let refused = state.lock().unwrap().refusal();
			assert_eq!(refused.code(), sys::ERR_INTERNAL);
			let gate = state.lock().unwrap().gate(3, Side::Read, &count_waker(&count));
			assert_eq!(gate, Gate::Failed(refused));
		}
	}

	#[test]
	fn a_requested_shutdown_stays_an_end_when_its_task_is_aborted() {
		let (state, count, mut dial) = waiting_loop();
		let end = DispatcherEnd::new(Arc::clone(&state));
		end_loop(&state, None);
		drop(end);

		assert!(matches!(dial.try_recv(), Err(oneshot::error::TryRecvError::Closed)));
		assert_eq!(state.lock().unwrap().refusal().code(), sys::ERR_CLOSED);
		let gate = state.lock().unwrap().gate(3, Side::Read, &count_waker(&count));
		assert_eq!(gate, Gate::End);
	}
}
