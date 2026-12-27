//! The teardown barrier: a task that outlives the handle that spawned it still
//! reports its outcome to endpoint release.

use std::future::Future;
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use tokio::sync::Notify;

/// The endpoint-surviving owner for tasks detached from a released handle: a
/// writer whose connection handle is gone, a peer still closing after its
/// handle was freed. The barrier retains the outstanding count and the first
/// failure bit until endpoint release claims them, after every admitted task
/// has either finished or spent its bounded deadline.
pub struct TaskBarrier {
	state: Mutex<BarrierState>,
	drained: Condvar,
	/// Wakes `settled`, which runs in a task and must not park its thread.
	settled: Notify,
}

struct BarrierState {
	active: usize,
	failed: bool,
	/// How many of the tasks outstanding at the first `settled` call are
	/// still outstanding. `None` until that call.
	unsettled: Option<usize>,
}

/// One or more tasks admitted to a teardown barrier ended without explicitly
/// committing success. This includes cancellation and panic as well as a
/// reported task failure. The barrier cannot safely erase any of them.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TaskFailure;

impl std::fmt::Display for TaskFailure {
	fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
		f.write_str("an admitted task did not complete successfully")
	}
}

impl std::error::Error for TaskFailure {}

impl TaskBarrier {
	pub fn new() -> Self {
		Self {
			state: Mutex::new(BarrierState {
				active: 0,
				failed: false,
				unsettled: None,
			}),
			drained: Condvar::new(),
			settled: Notify::new(),
		}
	}

	pub fn acquire(self: &Arc<Self>) -> TaskPermit {
		let mut state = self.lock();
		state.active += 1;
		let settles = state.unsettled.is_none();
		drop(state);
		TaskPermit {
			owner: self.clone(),
			succeeded: false,
			settles,
		}
	}

	pub fn record_failure(&self) {
		self.lock().failed = true;
	}

	pub fn wait(&self) -> Result<(), TaskFailure> {
		let mut state = self.lock();
		while state.active != 0 {
			state = self
				.drained
				.wait(state)
				.unwrap_or_else(|poisoned| poisoned.into_inner());
		}
		if state.failed { Err(TaskFailure) } else { Ok(()) }
	}

	/// A wait for every task outstanding at the first call, counted before
	/// this returns. A task admitted afterward is `wait`'s alone, so one that
	/// never ends cannot hold the future open. The failure bit stays for
	/// `wait`, which is where endpoint release claims it.
	pub fn settled(self: &Arc<Self>) -> impl Future<Output = ()> + Send + 'static {
		{
			let mut state = self.lock();
			let active = state.active;
			state.unsettled.get_or_insert(active);
		}
		let tasks = self.clone();
		async move {
			loop {
				// Created before the count is read, so a permit dropped
				// between the read and the await still wakes this task.
				let ended = tasks.settled.notified();
				if tasks.lock().unsettled == Some(0) {
					return;
				}
				ended.await;
			}
		}
	}

	/// These critical sections contain counters and a boolean only. No callback,
	/// allocation, or fallible transport operation runs while held. Recovering a
	/// poisoned container is therefore safe and keeps an unrelated panic from
	/// turning the library's release barrier into another panic.
	fn lock(&self) -> MutexGuard<'_, BarrierState> {
		self.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
	}
}

impl Default for TaskBarrier {
	fn default() -> Self {
		Self::new()
	}
}

/// Failure-by-default admission for one task. A normal result explicitly
/// marks success. Cancellation or panic drops the permit unfinished and is
/// therefore retained as a teardown failure instead of disappearing with the
/// Tokio `JoinHandle`.
pub struct TaskPermit {
	owner: Arc<TaskBarrier>,
	succeeded: bool,
	/// Admitted before the barrier's first `settled` call, which waits for it.
	settles: bool,
}

impl TaskPermit {
	pub fn succeed(mut self) {
		self.succeeded = true;
	}
}

impl Drop for TaskPermit {
	fn drop(&mut self) {
		let mut state = self.owner.lock();
		state.failed |= !self.succeeded;
		state.active -= 1;
		let drained = state.active == 0;
		let settled = match &mut state.unsettled {
			Some(unsettled) if self.settles => {
				*unsettled -= 1;
				*unsettled == 0
			}
			_ => false,
		};
		// Waking a task runs its waker, which stays outside the lock.
		drop(state);
		if drained {
			self.owner.drained.notify_all();
		}
		if settled {
			self.owner.settled.notify_waiters();
		}
	}
}

#[cfg(test)]
mod barrier_tests {
	use super::*;

	#[test]
	fn an_unfinished_permit_fails_the_barrier() {
		let tasks = Arc::new(TaskBarrier::new());
		drop(tasks.acquire());
		assert_eq!(tasks.wait(), Err(TaskFailure));
	}

	#[test]
	fn settled_waits_for_the_tasks_outstanding_at_its_first_call_and_leaves_the_failure_for_wait() {
		let runtime = tokio::runtime::Builder::new_current_thread()
			.enable_time()
			.build()
			.unwrap();
		let tasks = Arc::new(TaskBarrier::new());
		let held = tasks.acquire();
		let settled = tasks.settled();
		// A task admitted after the first call never ends here, and does not
		// hold the waiter, even one admitted before the waiter first runs.
		let late = tasks.acquire();
		let waiter = runtime.spawn(settled);
		runtime.block_on(tokio::task::yield_now());
		assert!(!waiter.is_finished());
		drop(held);
		runtime
			.block_on(async { tokio::time::timeout(std::time::Duration::from_secs(10), waiter).await })
			.expect("the dropped permit wakes the waiter")
			.unwrap();
		runtime.block_on(tasks.settled());
		drop(late);
		assert_eq!(tasks.wait(), Err(TaskFailure));
	}

	#[test]
	fn a_finished_permit_leaves_the_barrier_green() {
		let tasks = Arc::new(TaskBarrier::new());
		tasks.acquire().succeed();
		assert_eq!(tasks.wait(), Ok(()));
	}
}
