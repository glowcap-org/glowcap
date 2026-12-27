//! The teardown barrier: a task that outlives the handle that spawned it still
//! reports its outcome to endpoint release.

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
	/// `drained` for a task, which must not park its thread.
	idle: Notify,
}

struct BarrierState {
	active: usize,
	failed: bool,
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
			}),
			drained: Condvar::new(),
			idle: Notify::new(),
		}
	}

	pub fn acquire(self: &Arc<Self>) -> TaskPermit {
		self.lock().active += 1;
		TaskPermit {
			owner: self.clone(),
			succeeded: false,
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

	/// Return once no admitted task is outstanding. The failure bit stays for
	/// `wait`, which is where endpoint release claims it.
	pub async fn idle(&self) {
		loop {
			let mut drained = std::pin::pin!(self.idle.notified());
			// Registered before the count is read, so a permit dropped between
			// the read and the await still wakes this task.
			drained.as_mut().enable();
			if self.lock().active == 0 {
				return;
			}
			drained.await;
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
		// Waking a task runs its waker, which stays outside the lock.
		drop(state);
		if drained {
			self.owner.drained.notify_all();
			self.owner.idle.notify_waiters();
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
	fn idle_returns_when_the_last_permit_drops_and_leaves_the_failure_for_wait() {
		let runtime = tokio::runtime::Builder::new_current_thread()
			.enable_time()
			.build()
			.unwrap();
		let tasks = Arc::new(TaskBarrier::new());
		runtime.block_on(tasks.idle());
		let held = tasks.acquire();
		let waiter = runtime.spawn({
			let tasks = tasks.clone();
			async move { tasks.idle().await }
		});
		runtime.block_on(tokio::task::yield_now());
		assert!(!waiter.is_finished());
		drop(held);
		runtime
			.block_on(async { tokio::time::timeout(std::time::Duration::from_secs(10), waiter).await })
			.expect("the dropped permit wakes the waiter")
			.unwrap();
		assert_eq!(tasks.wait(), Err(TaskFailure));
	}

	#[test]
	fn a_finished_permit_leaves_the_barrier_green() {
		let tasks = Arc::new(TaskBarrier::new());
		tasks.acquire().succeed();
		assert_eq!(tasks.wait(), Ok(()));
	}
}
