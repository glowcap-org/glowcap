//! A drain that waits to start covers each kick asked for until it does.
use super::*;

#[cfg(not(target_arch = "wasm32"))]
#[tokio::test(start_paused = true)]
async fn changing_patience_after_adoption_wakes_the_driver() {
	use crate::abi_constants::{DRIVER_DEFAULT_HANDSHAKE_MS, DRIVER_DEFAULT_SETTLE_MS};
	tokio::task::LocalSet::new()
		.run_until(async {
			let host = Host::new_host();
			let driver = host
				.shared
				.ensure_driver_loop(DRIVER_DEFAULT_HANDSHAKE_MS, DRIVER_DEFAULT_SETTLE_MS)
				.unwrap();
			let wake = driver.step_activity();
			tokio::pin!(wake);
			wake.as_mut().enable();
			host.set_memory_patience(Duration::from_millis(10)).unwrap();
			tokio::time::timeout(Duration::ZERO, wake).await.unwrap();
			assert!(host.take_failures().unwrap().is_empty());
			host.close(crate::PendingWork::Cancel).await.unwrap();
		})
		.await;
}

#[test]
fn kicks_before_a_drain_starts_share_it() {
	let runtime = tokio::runtime::Builder::new_current_thread()
		.enable_all()
		.build()
		.expect("current-thread runtime");
	let host = Host::new_host();
	// A task its LocalSet never ran holds no later kick back.
	tokio::task::LocalSet::new().block_on(&runtime, async {
		host.shared.schedule_kick().unwrap();
	});
	assert_eq!(host.shared.owned_tasks.get(), 0);
	tokio::task::LocalSet::new().block_on(&runtime, async {
		for _ in 0..3 {
			host.shared.schedule_kick().unwrap();
		}
		assert_eq!(host.shared.owned_tasks.get(), 1, "one drain takes all three");
		tokio::task::yield_now().await;
		assert_eq!(host.shared.owned_tasks.get(), 0);
		host.shared.schedule_kick().unwrap();
		assert_eq!(
			host.shared.owned_tasks.get(),
			1,
			"a drain that started covers no later kick"
		);
		host.close(crate::PendingWork::Cancel).await.unwrap();
	});
}

#[test]
fn a_tell_refused_for_want_of_a_local_set_queues_nothing() {
	let runtime = tokio::runtime::Builder::new_current_thread()
		.enable_all()
		.build()
		.expect("current-thread runtime");
	let host = Host::new_host();
	let calls = Rc::new(Cell::new(0u32));
	let actor = host
		.spawn({
			let calls = Rc::clone(&calls);
			move |_, _| {
				calls.set(calls.get() + 1);
				Ok(Argument::Void)
			}
		})
		.unwrap();
	// Outside a LocalSet no drain can carry the send, so the Host is never asked to queue it.
	let refused = host.tell(&actor, "notify", &[]).unwrap_err();
	assert_eq!(refused.kind(), crate::ErrorKind::Internal);
	assert!(refused.to_string().contains("running LocalSet"), "{refused}");
	assert!(
		host.take_failures().unwrap().is_empty(),
		"a refusal is the caller's alone"
	);
	tokio::task::LocalSet::new().block_on(&runtime, async {
		host.shared.schedule_kick().unwrap();
		tokio::task::yield_now().await;
		assert_eq!(calls.get(), 0, "the refused tell queued nothing");
		host.tell(&actor, "notify", &[]).expect("the retry is the only send");
		tokio::task::yield_now().await;
		assert_eq!(calls.get(), 1, "a caller that retries on the error sends once");
		host.close(crate::PendingWork::Cancel).await.unwrap();
	});
}

/// Each action that fails is recorded once and never runs again. The drain goes
/// on with the actions behind it, and no later work waits for a retry.
#[tokio::test(start_paused = true)]
async fn a_failed_action_is_recorded_once_and_stops_no_other_work() {
	tokio::task::LocalSet::new()
		.run_until(async {
			let host = Host::new_host();
			let shared = host.shared();
			let calls = Rc::new(Cell::new(0));
			let counted = Rc::clone(&calls);
			let actor = host
				.spawn(move |_, _| {
					counted.set(counted.get() + 1);
					Ok(crate::Argument::Void)
				})
				.unwrap();
			let cancels = [1, 2].map(|ticket| {
				crate::action::Parked::planted(crate::host_action_gen::HostAction::CancelDial {
					ticket,
					route_index: 0,
				})
			});
			shared.kicks.planted.borrow_mut().extend(cancels);
			// Leaves neither action a task to run in.
			let owned = shared.owned_tasks.replace(usize::MAX);
			let drained = shared.drain().await;
			shared.owned_tasks.set(owned);
			assert!(drained.unwrap(), "the drain did not finish");
			host.tell(&actor, "notify", &[]).unwrap();
			tokio::time::sleep(std::time::Duration::from_millis(1)).await;
			assert_eq!(calls.get(), 1, "the failed action holds the Host's work");
			tokio::time::sleep(std::time::Duration::from_secs(1)).await;
			let failures = host.take_failures().unwrap();
			let operations: Vec<_> = failures.iter().map(|failure| failure.operation.as_str()).collect();
			assert_eq!(operations, ["host.action", "host.action"], "{failures:?}");
			host.close(crate::PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// The executor that runs the Host's clock can go away while others wait for
/// its next tick. They start the clock again on their own.
#[test]
fn a_tick_whose_local_set_is_dropped_wakes_every_waiter() {
	let runtime = tokio::runtime::Builder::new_current_thread()
		.enable_all()
		.start_paused(true)
		.build()
		.expect("current-thread runtime");
	let interval = std::time::Duration::from_millis(sys::HOST_MEMORY_RETRY_MS as u64);
	for starved in [false, true] {
		let shared = Host::new_host().shared();
		let waiter = tokio::task::LocalSet::new();
		let finished = Rc::new(Cell::new(false));
		let (clock, on_clock) = (tokio::task::LocalSet::new(), Rc::clone(&shared));
		clock.block_on(&runtime, async move {
			on_clock.kicks.starved.set(starved);
			if starved {
				assert!(!on_clock.drain().await.unwrap(), "the drain finished");
			} else {
				on_clock.start_tick();
			}
			assert!(on_clock.kicks.tick.get());
		});
		shared.kicks.starved.set(false);
		waiter.spawn_local({
			let (shared, finished) = (Rc::clone(&shared), Rc::clone(&finished));
			async move {
				if starved {
					shared.drained().await;
				} else {
					shared.next_tick().await;
				}
				finished.set(true);
			}
		});
		waiter.block_on(&runtime, async { tokio::time::sleep(interval / 2).await });
		assert!(!finished.get(), "nothing has ticked yet");
		drop(clock);
		waiter.block_on(&runtime, async { tokio::time::sleep(interval * 2).await });
		assert!(finished.get(), "starved={starved}: the waiter never woke");
	}
}

#[tokio::test(start_paused = true)]
async fn a_yielded_drain_observes_a_retry_owed_by_another_drain() {
	tokio::task::LocalSet::new()
		.run_until(async {
			let host = Host::new_host();
			let shared = host.shared();
			shared.kicks.planted.borrow_mut().push(crate::action::Parked::planted(
				crate::host_action_gen::HostAction::Resume,
			));
			let (first, ()) = tokio::join!(biased; shared.drain(), async {
				shared.kicks.starved.set(true);
				assert!(!shared.drain().await.unwrap());
				shared.kicks.starved.set(false);
			});
			assert!(!first.unwrap(), "the earlier drain skipped the retry delay");
			shared.drained().await;
			assert_eq!(host.take_failures().unwrap().len(), 1);
			host.close(crate::PendingWork::Cancel).await.unwrap();
		})
		.await;
}
