//! A step refused for want of a `LocalSet` keeps the Host and its queued work.

use super::*;

#[test]
fn a_committed_tell_survives_a_refused_step_and_is_delivered_once() {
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

	// Outside a LocalSet no step can be scheduled, yet the driver holds the send.
	host.tell(&actor, "notify", &[]).expect("the driver queued the send");
	let refused = shared
		.take_background_failure()
		.expect("the Host keeps the refused step");
	assert_eq!(refused.kind(), crate::ErrorKind::Internal);
	assert!(refused.to_string().contains("running LocalSet"), "{refused}");
	lp.guard_handle().expect("the refusal leaves the loop open");

	// A step its LocalSet never ran holds no later kick back.
	tokio::task::LocalSet::new().block_on(&runtime, async {
		lp.schedule_step().unwrap();
	});
	assert!(!lp.step_scheduled.get());

	tokio::task::LocalSet::new().block_on(&runtime, async {
		shared.schedule_kick().unwrap();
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
