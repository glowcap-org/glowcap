//! A drain that waits to start covers each kick asked for until it does.
use super::*;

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
		host.shared.take_background_failure().is_none(),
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

/// An action that fails in a drain is recorded under its own name, once, and
/// runs again.
#[tokio::test(start_paused = true)]
async fn a_failed_action_is_recorded_under_its_own_name() {
	tokio::task::LocalSet::new()
		.run_until(async {
			let host = Host::new_host();
			let shared = host.shared();
			// Leaves the action no task to run in.
			shared.owned_tasks.set(usize::MAX);
			let cancel = crate::host_action_gen::HostAction::CancelDial {
				ticket: 1,
				route_index: 0,
			};
			shared.kicks.unrun.borrow_mut().push(cancel);
			assert!(!shared.drain().await.unwrap());
			let failures = host.take_failures().unwrap();
			assert_eq!(failures.len(), 1, "{failures:?}");
			assert_eq!(failures[0].operation, "host.action");
			shared.owned_tasks.set(0);
			tokio::time::sleep(std::time::Duration::from_secs(1)).await;
			assert!(shared.kicks.unrun.borrow().is_empty(), "no retry ran the action");
			assert!(host.take_failures().unwrap().is_empty());
			host.close(crate::PendingWork::Cancel).await.unwrap();
		})
		.await;
}
