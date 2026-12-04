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
