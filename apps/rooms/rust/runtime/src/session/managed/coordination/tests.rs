//! Explicit activity retry signals only failed, retained membership owners.
use super::*;
use crate::session::managed::supervision;
use std::{future::Future, num::NonZeroU64, rc::Rc};

#[derive(Clone)]
pub struct Platform;
impl Tasks for Platform {
	type Task = tokio::task::JoinHandle<()>;
	fn spawn(&self, work: impl Future<Output = ()> + 'static) -> Self::Task {
		tokio::task::spawn_local(work)
	}
}
impl Deadline for Platform {
	fn monotonic_millis(&self) -> u64 {
		0
	}
	async fn within<T>(&self, ms: u64, work: impl Future<Output = T>) -> Option<T> {
		tokio::time::timeout(std::time::Duration::from_millis(ms), work)
			.await
			.ok()
	}
}

#[tokio::test]
async fn explicit_retry_does_not_restart_ready_pending_or_retiring_workers() {
	rooms_testing::local_set::run(async {
		// The session's retry and the person's retry of one row id, whatever
		// its kind, each reach only the failed worker.
		for person in [false, true] {
			let budget = Rc::new(supervision::Budget::default());
			let mut memberships = Memberships::default();
			let mut retries = Vec::new();
			for (id, state) in ["ready", "failed", "pending", "retiring"].into_iter().enumerate() {
				let membership =
					supervision::spawn(&Platform, &budget, state.into(), None, move |mut signals| async move {
						match state {
							"ready" => {
								signals.ready.send_replace(Some(Ok(())));
							}
							"failed" => {
								signals.ready.send_replace(Some(Err(Error::admission(
									rooms_application::admission::Refusal::Throttled {
										class: rooms_application::admission::Class::Join,
										retry_ms: 60000,
									},
									None,
								))));
							}
							"retiring" => {
								signals
									.finished
									.send_replace(Some(Err(Error::uncertain("cleanup pending"))));
							}
							_ => {}
						}
						let _ = signals.stopping.changed().await;
						Ok(())
					});
				retries.push(membership.retry_signal().subscribe());
				let field = NonZeroU64::new(id as u64 + 1).unwrap();
				memberships.entries.insert(
					MembershipTarget::Direct(state.into()),
					Entry {
						origin: Origin::Direct {
							directory: rooms_application::fields::Text::new("directory".into()).unwrap(),
							peer: rooms_application::fields::Text::new(state.into()).unwrap(),
							access: None,
							introduction: None,
							source: custody::FieldKey::new(field, field),
						},
						worker: Worker::Running(membership),
						seated: None,
					},
				);
			}
			tokio::task::yield_now().await;
			if person {
				for id in ["ready", "failed", "pending", "retiring", "absent"] {
					// A pending worker is under way without the retry, and the next
					// reconciliation starts the one that has no worker.
					assert_eq!(
						memberships.retry(id),
						matches!(id, "failed" | "pending" | "absent"),
						"{id}"
					);
				}
			} else {
				memberships.retry_failed();
			}
			for (index, retry) in retries.iter().enumerate() {
				assert_eq!(*retry.borrow(), u64::from(index == 1), "wrong worker received retry");
			}
			drop(memberships);
			tokio::task::yield_now().await;
			assert_eq!(budget.active(), 0, "fixture workers must finish their owned cleanup");
		}
	})
	.await;
}

pub fn directory_reached_through(access: u64) -> workspace::Intent {
	let key = |slot: u64| format!("{slot:016x}{:016x}", 1);
	workspace::Intent::decode(
		&serde_json::json!({"version":1,"directories":[{"id":"d","access":key(access),"name":null,"source":key(3),
			"inbox":key(4),"home":true,"nick":"bot","nickAllocation":"exact","standing":null}],
			"conversations":[],"invitations":[],"active":null,"standing":"","ignored":[],"keepHistory":false,
			"connection":"fastest","archive":null,"archiveControl":null,"operators":[],"peering":[]})
		.to_string(),
	)
	.unwrap()
}

/// A directory keeps its id when its address changes, so a refusal through the
/// old address must not be told of the new one.
#[test]
fn a_replaced_address_takes_its_failure_with_it() {
	let (before, after) = (directory_reached_through(1), directory_reached_through(2));
	let target = MembershipTarget::Directory("d".into());
	let mut memberships = Memberships::<Platform>::default();
	memberships.entries.insert(
		target.clone(),
		Entry {
			origin: Origin::directory(&before.directories.as_slice()[0]).unwrap(),
			worker: Worker::Refused(Error::closed("the old address is gone")),
			seated: None,
		},
	);
	let told = |intent: &workspace::Intent| {
		let mut report = MembershipReport::default();
		memberships.append_status(intent, &mut report);
		report
	};
	let failed = told(&before);
	assert_eq!(failed.failures.len(), 1, "the row it was asked for hears its failure");
	assert!(told(&after).failures.is_empty(), "the new address hears nothing of it");
	assert!(!memberships.outrun(&before, &before, &failed));
	assert!(memberships.outrun(&before, &after, &failed));
}

/// Reconciliation makes way until the entry is due, so a refusal kept here
/// would have it ask again without end.
#[tokio::test]
async fn a_refused_worker_makes_way_and_the_seat_before_it_stays() {
	rooms_testing::local_set::run(async {
		let budget = Rc::new(supervision::Budget::default());
		let seated = supervision::spawn(&Platform, &budget, "d".into(), None, |mut signals| async move {
			let _ = signals.stopping.changed().await;
			Ok(())
		});
		let mut entry = Entry {
			origin: Origin::directory(&directory_reached_through(1).directories.as_slice()[0]).unwrap(),
			worker: Worker::Refused(Error::closed("the way in was refused")),
			seated: Some(seated),
		};
		entry.make_way().await.unwrap();
		assert!(entry.is_due() && entry.holds_seat());
	})
	.await;
}

/// Reconciliation reports a worker it could not close on every pass. The
/// earlier report has to agree, or the page hears the same failure as new
/// each time.
#[tokio::test]
async fn a_worker_that_failed_to_close_is_still_reported_once_its_address_is_replaced() {
	rooms_testing::local_set::run(async {
		let (before, after) = (directory_reached_through(1), directory_reached_through(2));
		let budget = Rc::new(supervision::Budget::default());
		let membership = supervision::spawn(&Platform, &budget, "d".into(), None, |mut signals| async move {
			signals
				.finished
				.send_replace(Some(Err(Error::uncertain("cleanup pending"))));
			let _ = signals.stopping.changed().await;
			Ok(())
		});
		tokio::task::yield_now().await;
		let target = MembershipTarget::Directory("d".into());
		let mut memberships = Memberships::<Platform>::default();
		memberships.entries.insert(
			target.clone(),
			Entry {
				origin: Origin::directory(&before.directories.as_slice()[0]).unwrap(),
				worker: Worker::Running(membership),
				seated: None,
			},
		);
		let mut report = MembershipReport::default();
		memberships.append_status(&after, &mut report);
		assert_eq!(report.failures.len(), 1);
		assert_eq!(report.failures[0].0, target);
	})
	.await;
}
