//! Endpoint shutdown: release's wait runs as a task and reports once.

use super::*;
use glowcap_sidecar_runtime::TaskFailure;
use std::time::Instant;

/// The shutdown record, or nothing once the bound has passed.
fn shutdown_record(readiness: &Readiness) -> Vec<GlowcapWebrtcReadyEvent> {
	let deadline = Instant::now() + Duration::from_secs(10);
	loop {
		let events = drain_records(readiness, 1);
		if !events.is_empty() || Instant::now() >= deadline {
			return events;
		}
		std::thread::sleep(Duration::from_millis(1));
	}
}

#[test]
fn shutdown_waits_for_admitted_tasks_and_reports_once() {
	let shared = test_shared(7);
	let endpoint = &shared.endpoint;
	let driver = endpoint.driver_readiness.open().unwrap();
	let signaling = endpoint.readiness.open().unwrap();
	let closing = endpoint.close_tasks.acquire();

	assert_eq!(endpoint.shutdown(), WOULD_BLOCK);
	std::thread::sleep(Duration::from_millis(50));
	assert!(drain_records(driver, 1).is_empty());
	assert_eq!(endpoint.shutdown(), WOULD_BLOCK);

	closing.succeed();
	let events = shutdown_record(driver);
	assert_eq!(events.len(), 1);
	assert_eq!((events[0].subject, events[0].events), (0, EV_SHUTDOWN));
	assert_eq!(endpoint.shutdown(), OK);
	assert!(drain_records(driver, 1).is_empty());
	// The driver asked for the shutdown, so the caller's own subscription
	// hears nothing of it.
	assert!(drain_records(signaling, 1).is_empty());
	assert_eq!(endpoint.close_tasks.wait(), Ok(()));
}

#[test]
fn shutdown_does_not_wait_for_a_task_admitted_after_it_was_asked() {
	let shared = test_shared(7);
	let endpoint = &shared.endpoint;
	let driver = endpoint.driver_readiness.open().unwrap();
	let closing = endpoint.close_tasks.acquire();

	assert_eq!(endpoint.shutdown(), WOULD_BLOCK);
	// A peer the caller makes now may never close.
	let late = endpoint.close_tasks.acquire();
	closing.succeed();
	assert_eq!(shutdown_record(driver).len(), 1);
	assert_eq!(endpoint.shutdown(), OK);
	late.succeed();
	assert_eq!(endpoint.close_tasks.wait(), Ok(()));
}

#[test]
fn shutdown_leaves_a_task_failure_for_release() {
	let shared = test_shared(7);
	let endpoint = &shared.endpoint;
	let driver = endpoint.driver_readiness.open().unwrap();
	let closing = endpoint.close_tasks.acquire();

	assert_eq!(endpoint.shutdown(), WOULD_BLOCK);
	drop(closing);
	assert_eq!(shutdown_record(driver).len(), 1);
	assert_eq!(endpoint.shutdown(), OK);
	assert_eq!(endpoint.close_tasks.wait(), Err(TaskFailure));
}
