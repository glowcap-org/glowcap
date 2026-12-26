//! A verb refused for want of a `LocalSet` queues nothing and leaves the loop open.

use super::*;

#[test]
fn a_tell_refused_for_want_of_a_local_set_is_delivered_once_on_retry() {
	let runtime = tokio::runtime::Builder::new_current_thread()
		.enable_all()
		.build()
		.expect("current-thread runtime");
	let lp = LoopShared::open(sys::DRIVER_DEFAULT_HANDSHAKE_MS, sys::DRIVER_DEFAULT_SETTLE_MS).unwrap();
	let shared = lp.wrapper_host().unwrap();
	let host = crate::host::Host::from_shared(Rc::clone(&shared));
	let calls = Rc::new(Cell::new(0u32));
	let actor = host
		.spawn({
			let calls = Rc::clone(&calls);
			move |_, _| {
				calls.set(calls.get() + 1);
				Ok(crate::Argument::Void)
			}
		})
		.unwrap();

	// Outside a LocalSet no step can carry the send, so the driver is never asked to queue it.
	let refused = host.tell(&actor, "notify", &[]).unwrap_err();
	assert_eq!(refused.kind(), crate::ErrorKind::Internal);
	assert!(refused.to_string().contains("running LocalSet"), "{refused}");
	assert!(
		shared.take_background_failure().is_none(),
		"a refusal is the caller's alone"
	);
	lp.guard_handle().expect("the refusal leaves the loop open");

	// A step its LocalSet never ran holds no later kick back.
	tokio::task::LocalSet::new().block_on(&runtime, async {
		lp.schedule_step().unwrap();
	});
	assert!(!lp.step_scheduled.get());

	tokio::task::LocalSet::new().block_on(&runtime, async {
		host.tell(&actor, "notify", &[]).expect("the retry is the only send");
		tokio::time::timeout(std::time::Duration::from_secs(2), async {
			while calls.get() == 0 {
				tokio::task::yield_now().await;
			}
		})
		.await
		.expect("the queued tell is delivered");
		drop(actor);
		host.close(crate::PendingWork::Cancel).await.unwrap();
	});
	assert_eq!(calls.get(), 1, "the tell is delivered exactly once");
}
