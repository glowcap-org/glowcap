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
	pub(super) closed: bool,
}

#[derive(Default)]
pub(super) struct LoopState {
	pub(super) conns: HashMap<usize, ConnSlot>,
	pub(super) dials: HashMap<usize, oneshot::Sender<Result<usize>>>,
	closed: bool,
	/// Why the dispatcher ended by itself. `None` while it runs and after a
	/// requested shutdown.
	failure: Option<Error>,
}

/// What a reader does after the library reported no buffered bytes.
#[derive(Debug, PartialEq)]
pub(super) enum ReadGate {
	/// A readiness record arrived first: ask the library again.
	Probe,
	/// Nothing is recorded: the waker is stored for the next record.
	Park,
	/// Local teardown ended the connection.
	End,
	/// The connection closed and the library still holds no bytes and no end of stream.
	Lost,
	/// The dispatcher ended by itself, so no later record can arrive.
	Failed(Error),
}

impl LoopState {
	/// Decide a read that found nothing buffered. A recorded edge is spent on one more probe before a close
	/// counts, because a close record also marks the slot readable and the library returns buffered bytes
	/// ahead of its end of stream. Checking the close first would drop a final frame that arrived with it.
	pub(super) fn read_gate(&mut self, key: usize, waker: &Waker) -> ReadGate {
		match self.conns.get_mut(&key) {
			None => ReadGate::End,
			Some(slot) if slot.readable => {
				slot.readable = false;
				ReadGate::Probe
			}
			Some(slot) if slot.closed => match &self.failure {
				Some(failure) => ReadGate::Failed(failure.clone()),
				None if self.closed => ReadGate::End,
				None => ReadGate::Lost,
			},
			Some(slot) => {
				slot.read_waker = Some(waker.clone());
				ReadGate::Park
			}
		}
	}

	/// Track a connection. One registered after the dispatcher ended starts
	/// closed, because no later event can wake its reader or writer.
	pub(super) fn admit_conn(&mut self, key: usize) {
		self.conns.insert(
			key,
			ConnSlot {
				closed: self.closed,
				..ConnSlot::default()
			},
		);
	}

	/// Track a dial, or refuse it once the dispatcher ended: nothing would
	/// deliver its result, so its future would never finish.
	pub(super) fn admit_dial(&mut self, request_id: usize, sender: oneshot::Sender<Result<usize>>) -> Result<()> {
		if self.closed {
			return Err(self.refusal());
		}
		self.dials.insert(request_id, sender);
		Ok(())
	}

	/// What a dial receives once the dispatcher ended.
	fn refusal(&self) -> Error {
		self.failure
			.clone()
			.unwrap_or_else(|| Error::from_code(sys::ERR_CLOSED))
	}

	/// The error for a write on a closed connection.
	pub(super) fn closed_write(&self) -> io::Error {
		match &self.failure {
			Some(failure) => io::Error::other(failure.to_string()),
			None => io::Error::new(io::ErrorKind::BrokenPipe, "iroh session closed"),
		}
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
			slot.closed = true;
			wakers.extend(slot.read_waker.take());
			wakers.extend(slot.write_waker.take());
		}
		EndedWaiters {
			wakers,
			dials: self.dials.drain().map(|(_, sender)| sender).collect(),
			refusal: self.refusal(),
		}
	}
}

/// The waiters an ended loop owes a wake, settled after its lock is released.
struct EndedWaiters {
	wakers: Vec<Waker>,
	dials: Vec<oneshot::Sender<Result<usize>>>,
	refusal: Error,
}

pub(super) fn end_loop(state: &Mutex<LoopState>, failure: Option<Error>) {
	let ended = lock_iroh(state, "iroh-loop-state-lock-poison").end(failure);
	for sender in ended.dials {
		// A failed send means the dial future was cancelled, and the map no
		// longer owns a connection handle.
		drop(sender.send(Err(ended.refusal.clone())));
	}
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
// released). An accept record carries a null connection.
pub(super) fn dispatch(st: &mut LoopState, conn_key: usize, events: u32, wakers: &mut ReadyWakers) {
	if events & GLOWCAP_IROH_EV_ACCEPT != 0 {
		// The server's `accept` claims the connection, so no task waits on
		// this record.
		return;
	}
	if let Some(slot) = st.conns.get_mut(&conn_key) {
		if events & GLOWCAP_IROH_EV_CLOSED != 0 {
			slot.closed = true;
		}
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
		assert!(!state.conns[&3].closed);

		state.closed = true;
		let (sender, _receiver) = oneshot::channel();
		let refused = state
			.admit_dial(2, sender)
			.expect_err("no dispatcher is left to finish it");
		assert_eq!(refused.code(), sys::ERR_CLOSED);
		assert!(!state.dials.contains_key(&2));
		state.admit_conn(4);
		assert!(state.conns[&4].closed);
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
	fn a_close_record_is_probed_before_it_ends_a_read() {
		let count = Arc::new(AtomicUsize::new(0));
		let waker = count_waker(&count);
		let mut state = LoopState::default();
		state.conns.insert(3, ConnSlot::default());
		assert_eq!(state.read_gate(3, &waker), ReadGate::Park);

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
		assert_eq!(state.read_gate(3, &waker), ReadGate::Probe);
		assert_eq!(state.read_gate(3, &waker), ReadGate::Lost);

		state.closed = true;
		assert_eq!(state.read_gate(3, &waker), ReadGate::End);
		assert_eq!(state.read_gate(4, &waker), ReadGate::End);
	}

	/// A loop with one parked reader and one pending dial.
	type Waiting = (
		Arc<Mutex<LoopState>>,
		Arc<AtomicUsize>,
		oneshot::Receiver<Result<usize>>,
	);

	fn waiting_loop() -> Waiting {
		let count = Arc::new(AtomicUsize::new(0));
		let mut state = LoopState::default();
		let (sender, receiver) = oneshot::channel();
		state.admit_dial(1, sender).unwrap();
		state.admit_conn(3);
		assert_eq!(state.read_gate(3, &count_waker(&count)), ReadGate::Park);
		(Arc::new(Mutex::new(state)), count, receiver)
	}

	#[test]
	fn a_readiness_failure_reaches_reads_writes_and_dials_with_its_cause() {
		let (state, count, mut dial) = waiting_loop();
		let cause = readiness_failure(io::Error::other("the reactor is gone"));
		DispatcherEnd::new(Arc::clone(&state)).finish(Err(cause.clone()));

		assert_eq!(count.load(Ordering::Relaxed), 1);
		assert_eq!(dial.try_recv(), Ok(Err(cause.clone())));
		// A shutdown after the failure keeps the cause.
		end_loop(&state, None);
		let mut state = state.lock().unwrap();
		let waker = count_waker(&count);
		assert_eq!(state.read_gate(3, &waker), ReadGate::Failed(cause.clone()));
		assert!(state.closed_write().to_string().contains("the reactor is gone"));
		let (sender, _receiver) = oneshot::channel();
		assert_eq!(state.admit_dial(2, sender), Err(cause.clone()));
		state.admit_conn(4);
		assert_eq!(state.read_gate(4, &waker), ReadGate::Failed(cause));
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
			let refused = dial.try_recv().unwrap().unwrap_err();
			assert_eq!(refused.code(), sys::ERR_INTERNAL);
			let gate = state.lock().unwrap().read_gate(3, &count_waker(&count));
			assert_eq!(gate, ReadGate::Failed(refused));
		}
	}

	#[test]
	fn a_requested_shutdown_stays_an_end_when_its_task_is_aborted() {
		let (state, count, mut dial) = waiting_loop();
		let end = DispatcherEnd::new(Arc::clone(&state));
		end_loop(&state, None);
		drop(end);

		assert_eq!(dial.try_recv().unwrap().unwrap_err().code(), sys::ERR_CLOSED);
		let gate = state.lock().unwrap().read_gate(3, &count_waker(&count));
		assert_eq!(gate, ReadGate::End);
	}
}
