use std::sync::{LockResult, Mutex, MutexGuard};

use crate::{Error, Result, sys};

/// No iroh mutex protects an application invariant: critical sections only
/// move owned task handles, readiness flags, wakers, and channel endpoints.
/// If a panic poisons one, the contained values remain valid. Recover the
/// guard, clear the sticky poison bit, and publish the containment event rather
/// than turning every later library call into another process panic.
pub(super) fn lock_iroh<'a, T>(mutex: &'a Mutex<T>, source: &'static str) -> MutexGuard<'a, T> {
	recover_iroh_lock(mutex, mutex.lock(), source)
}

fn recover_iroh_lock<'a, T>(
	mutex: &'a Mutex<T>,
	result: LockResult<MutexGuard<'a, T>>,
	source: &'static str,
) -> MutexGuard<'a, T> {
	match result {
		Ok(guard) => guard,
		Err(poisoned) => {
			let guard = poisoned.into_inner();
			mutex.clear_poison();
			crate::record_runtime_failure(
				crate::FailureLayer::Transport,
				source,
				Error::with_detail(sys::ERR_INTERNAL, "iroh synchronization state was poisoned".to_string()),
			);
			guard
		}
	}
}

/// Join one task this binding spawned. A task that panicked or was cancelled
/// by its runtime reports that reason, so its owner can tell the two apart.
pub(super) async fn join_iroh_task<T>(task: tokio::task::JoinHandle<T>, name: &'static str) -> Result<T> {
	task.await
		.map_err(|failure| Error::with_detail(sys::ERR_INTERNAL, format!("{name} did not finish: {failure}")))
}

#[cfg(test)]
mod tests {
	use super::*;
	use std::sync::Mutex;

	#[tokio::test]
	async fn a_task_that_panicked_reports_its_message() {
		let task = tokio::spawn(async { panic!("readiness fd vanished") });
		let failure = join_iroh_task(task, "iroh readiness task").await.unwrap_err();
		let message = failure.message().unwrap_or_default();
		assert!(message.starts_with("iroh readiness task did not finish"), "{message}");
		assert!(message.contains("readiness fd vanished"), "{message}");
	}

	#[test]
	fn poisoned_internal_mutex_is_recovered_and_diagnosed() {
		let _serial = crate::RUNTIME_FAILURE_TEST_LOCK
			.lock()
			.unwrap_or_else(std::sync::PoisonError::into_inner);
		crate::take_runtime_failures();
		let value = Mutex::new(7usize);
		let guard = value.lock().unwrap();
		let recovered = recover_iroh_lock(&value, Err(std::sync::PoisonError::new(guard)), "iroh-test-lock-poison");
		assert_eq!(*recovered, 7);
		drop(recovered);
		assert!(!value.is_poisoned());
		let diagnostics = crate::take_runtime_failures();
		assert!(diagnostics.iter().any(|failure| {
			failure.operation == "iroh-test-lock-poison"
				&& failure.primary_message == "iroh synchronization state was poisoned"
		}));
	}
}
