//! The endpoint's private Tokio runtime, run from any caller and reaped without
//! Tokio's in-runtime destructor.

use std::future::Future;
use std::panic::resume_unwind;
use std::time::Duration;

use tokio::runtime::{Handle, Runtime};
use tokio::task::JoinHandle;

/// Own the endpoint's private runtime without ever dropping it through Tokio's
/// panicking in-runtime destructor. Sidecar calls may legally originate from a
/// Rust application already inside another Tokio runtime: `Runtime::drop`
/// panics there, while `shutdown_background` is explicitly safe. Endpoint
/// teardown first joins every task its barrier admitted, so this is only the
/// final non-parking runtime reap.
pub struct RuntimeOwner(Option<Runtime>);

impl RuntimeOwner {
	pub fn new(runtime: Runtime) -> Self {
		Self(Some(runtime))
	}

	fn get(&self) -> &Runtime {
		self.0.as_ref().unwrap()
	}

	pub fn handle(&self) -> &Handle {
		self.get().handle()
	}

	/// Run one synchronous C-ABI operation on the endpoint's private runtime.
	/// Tokio refuses nested `Runtime::block_on`. A multithreaded ambient runtime
	/// yields its worker with `block_in_place`, while a current-thread runtime
	/// borrows one scoped helper thread instead of turning an ordinary library
	/// call into a panic.
	pub fn block_on<F>(&self, future: F) -> F::Output
	where
		F: Future + Send,
		F::Output: Send,
	{
		if let Ok(ambient) = Handle::try_current() {
			if ambient.runtime_flavor() == tokio::runtime::RuntimeFlavor::MultiThread {
				return tokio::task::block_in_place(|| self.get().block_on(future));
			}
			return std::thread::scope(|scope| match scope.spawn(|| self.get().block_on(future)).join() {
				Ok(value) => value,
				Err(panic) => resume_unwind(panic),
			});
		}
		self.get().block_on(future)
	}

	/// `block_on` for an operation that waits on no peer, so one that outlives
	/// `bound` is stuck. `None` then, and the future is dropped where it last
	/// yielded. The caller holds a thread the application schedules on, and this
	/// is what gives that thread back.
	pub fn block_on_within<F>(&self, bound: Duration, future: F) -> Option<F::Output>
	where
		F: Future + Send,
		F::Output: Send,
	{
		self.block_on(async { tokio::time::timeout(bound, future).await.ok() })
	}

	pub fn spawn<F>(&self, future: F) -> JoinHandle<F::Output>
	where
		F: Future + Send + 'static,
		F::Output: Send + 'static,
	{
		self.get().spawn(future)
	}
}

/// Run `future` on `rt` and park this thread until it ends. The runtime polls
/// it and this thread waits on a channel, because `Handle::block_on` panics
/// when the caller is itself inside a Tokio runtime. `None` when the task
/// ended without an output: it panicked, or its runtime shut down.
pub fn park_on<F>(rt: &Handle, future: F) -> Option<F::Output>
where
	F: Future + Send + 'static,
	F::Output: Send + 'static,
{
	let (done, output) = std::sync::mpsc::sync_channel(1);
	drop(rt.spawn(async move {
		// best-effort: the receiver outlives this send, since the caller waits for it.
		let _ = done.send(future.await);
	}));
	output.recv().ok()
}

impl Drop for RuntimeOwner {
	fn drop(&mut self) {
		if let Some(runtime) = self.0.take() {
			runtime.shutdown_background();
		}
	}
}

#[cfg(test)]
mod runtime_tests {
	use super::*;

	#[test]
	fn private_runtime_calls_work_inside_an_ambient_runtime() {
		let private = RuntimeOwner::new(
			tokio::runtime::Builder::new_multi_thread()
				.worker_threads(1)
				.enable_all()
				.build()
				.unwrap(),
		);
		let ambient = tokio::runtime::Builder::new_current_thread()
			.enable_all()
			.build()
			.unwrap();
		ambient.block_on(async {
			assert_eq!(private.block_on(async { 42 }), 42);
		});
	}

	#[test]
	fn private_runtime_calls_work_inside_a_multithreaded_ambient_runtime() {
		let private = RuntimeOwner::new(
			tokio::runtime::Builder::new_multi_thread()
				.worker_threads(1)
				.enable_all()
				.build()
				.unwrap(),
		);
		let ambient = tokio::runtime::Builder::new_multi_thread()
			.worker_threads(1)
			.enable_all()
			.build()
			.unwrap();
		ambient.block_on(async {
			assert_eq!(private.block_on(async { 42 }), 42);
		});
	}

	#[test]
	fn a_bounded_call_gives_its_thread_back_when_the_operation_never_finishes() {
		let private = RuntimeOwner::new(
			tokio::runtime::Builder::new_multi_thread()
				.worker_threads(1)
				.enable_all()
				.build()
				.unwrap(),
		);
		let bound = Duration::from_millis(20);
		assert_eq!(private.block_on_within(bound, async { 42 }), Some(42));
		assert_eq!(private.block_on_within(bound, std::future::pending::<u8>()), None);
	}
}
