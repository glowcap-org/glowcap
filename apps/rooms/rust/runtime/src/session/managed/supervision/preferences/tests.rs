//! A standing inspection consumes its supplied snapshot without another read or command.
use super::*;
use crate::session::managed::inbox;
use std::{num::NonZeroUsize, pin::Pin};

#[derive(Clone)]
struct Platform;
impl Tasks for Platform {
	type Task = Pin<Box<dyn Future<Output = ()>>>;
	fn spawn(&self, work: impl Future<Output = ()> + 'static) -> Self::Task {
		// Retain background owners without polling them. Only the explicit
		// reconciliation below can read this fixture's workspace.
		Box::pin(work)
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
impl crate::wall_clock::WallClock for Platform {
	fn unix_millis(&self) -> core::result::Result<u64, crate::wall_clock::Error> {
		Ok(0)
	}
}
fn key<K>() -> custody::FieldKey<K> {
	custody::FieldKey::new(NonZeroU64::new(1).unwrap(), NonZeroU64::new(1).unwrap())
}
fn intent() -> workspace::Intent {
	let mut intent = workspace::Intent::empty();
	intent.directories = serde_json::from_value(serde_json::json!([{
		"id": "directory", "access": key::<custody::DirectoryAccess>(), "home": true,
		"nick": "peer", "nickAllocation": "exact", "standing": null
	}]))
	.unwrap();
	intent.conversations = serde_json::from_str(
		&serde_json::json!([{
			"kind": "room", "id": "conversation", "directory": "directory", "name": "room",
			"source": key::<custody::SessionAccess>(), "inbox": key::<custody::RoomInbox>(),
			"seat": key::<custody::RoomSeat>(), "reconnect": "manual", "standing": "away", "draft": ""
		}])
		.to_string(),
	)
	.unwrap();
	intent
}

/// What `Membership::retry` does to a worker: a status that is not ready
/// becomes pending, then the retry is raised.
fn membership_retry(ready: &watch::Sender<Option<Result<()>>>, retry: &watch::Sender<u64>) {
	if !matches!(&*ready.borrow(), Some(Ok(()))) {
		ready.send_replace(None);
	}
	retry.send_modify(|generation| *generation = generation.wrapping_add(1));
}

#[tokio::test]
async fn unchanged_standing_and_admission_retries_preserve_selection_and_cancellation() {
	rooms_testing::local_set::run(inspect()).await;
}
async fn inspect() {
	let host = glowcap::Host::from_seed([221; 32]).unwrap();
	let reads = Rc::new(Cell::new(0));
	let current_intent = Rc::new(std::cell::RefCell::new(intent()));
	let refusing = Rc::new(Cell::new(false));
	let source = host
		.spawn({
			let reads = reads.clone();
			let current_intent = current_intent.clone();
			let refusing = refusing.clone();
			move |verb, args| {
				if refusing.get() {
					return Err("the owner refused the read".into());
				}
				match verb {
					Some("snapshot") => assert!(args.is_empty()),
					Some("continue-workspace") => {
						assert_eq!(args.len(), 2);
						assert_eq!(args[1].as_i64(), Some(1), "only the private snapshot is permitted");
					}
					_ => panic!("unchanged standing cannot dispatch {verb:?}"),
				}
				reads.set(reads.get() + 1);
				Ok(Argument::List(vec![
					1.into(),
					serde_json::to_string(&*current_intent.borrow()).unwrap().into(),
				]))
			}
		})
		.unwrap();
	let owner = Session::new(host.clone(), Platform, NonZeroUsize::new(8192).unwrap());
	owner.bind(source.clone(), source.clone()).unwrap();
	let intent = intent();
	let workspace::Conversation::Room(room) = &intent.conversations.as_slice()[0] else {
		unreachable!()
	};
	let selected = workspace::InboxSelection::Room {
		id: room.id.clone(),
		directory: room.directory.clone(),
		nickname: workspace::RoomNickname::select(&intent, &room.directory).unwrap(),
		access: room.access,
		accepted: room.accepted,
		public_entry: room.public_entry.clone(),
		publication: room.publication.clone(),
		source: room.source.unwrap(),
		inbox: room.inbox.unwrap(),
	};
	let workspace = Workspace::local(host.clone(), Platform, source.clone());
	let inbox = inbox::open(
		&host,
		Platform,
		workspace.clone(),
		selected.clone(),
		owner.state.inboxes.clone(),
		|_, _, _, _| panic!("no incoming calls in a standing inspection"),
	)
	.unwrap();
	let (_stop, stopping) = watch::channel(false);
	let (_retry, retrying) = watch::channel(0);
	let (hear, heard) = watch::channel(0);
	let places: Rc<places::Places> = Rc::default();
	places.open();
	let mut worker = Worker {
		writer: owner.state.writer.clone(),
		awaited: owner.state.awaited.clone(),
		budget: Rc::downgrade(&owner.state.memberships),
		lease: Some(Lease::Room(key())),
		inbox,
		selected,
		ready: watch::channel(None).0,
		finished: watch::channel(None).0,
		stopping,
		retrying,
		workspace,
		changes: owner.changes().unwrap(),
		installed: true,
		live: true,
		connection_expiry_pending: false,
		platform: Platform,
		retirement: None,
		recovery: owner.state.discovery_refresh.clone(),
		submission: None,
		rate_retry: rate_retry::Window::default(),
		profile_updates: None,
		heard,
		resends: rate_retry::Paced::new("membership-test", places.clone()),
		places,
		preferences: Preferences {
			away: Some("away".into()),
			..Default::default()
		},
	};
	let advised_ms = 1000;
	assert!(worker.rate_retry.delay(advised_ms, 0).is_some());
	assert!(
		worker
			.apply_preferences(
				"inspection",
				Some(Snapshot {
					revision: 1,
					intent: intent.clone()
				}),
				places::Side::Background,
			)
			.await
			.unwrap()
	);
	assert_eq!(reads.get(), 0, "the caller already read the snapshot");
	assert!(
		worker.rate_retry.delay(advised_ms, 60_000).is_some(),
		"confirmed standing must finish the previous incident's retry window"
	);
	assert!(
		worker
			.apply_preferences("inspection", None, places::Side::Person)
			.await
			.unwrap()
	);
	assert_eq!(reads.get(), 1, "startup without a snapshot reads once");
	// An observer seat may not say it is away, so a standing it inherits
	// stays in intent and reaches no command.
	let mut observer = retirement::Owner::new(host.clone());
	observer.profile = Some((profile::Seat::new(key()), worker.inbox.origin().clone()));
	worker.retirement = Some(Rc::new(observer));
	worker.preferences.away = Some(String::new());
	let observed = worker.apply_preferences(
		"inspection",
		Some(Snapshot {
			revision: 1,
			intent: intent.clone(),
		}),
		places::Side::Background,
	);
	assert!(
		tokio::time::timeout(std::time::Duration::from_secs(5), observed)
			.await
			.expect("an observer's standing dispatched a command")
			.unwrap()
	);
	assert!(worker.preferences.pending.is_none());
	worker.retirement = None;
	worker.preferences.away = Some("away".into());
	let mut retired = intent;
	retired.conversations = Default::default();
	assert!(
		!worker
			.apply_preferences(
				"inspection",
				Some(Snapshot {
					revision: 2,
					intent: retired
				}),
				places::Side::Background,
			)
			.await
			.unwrap()
	);
	assert_eq!(reads.get(), 1, "an obsolete selection cannot reacquire newer intent");
	// Exhausting the finite automatic window must retain this stage without
	// dispatch. Only an explicit retry of the same worker resumes its attempt.
	worker.rate_retry = rate_retry::Window::new("finite");
	let attempts = Rc::new(Cell::new(0));
	let counter = attempts.clone();
	{
		let waiting = worker.stage(|| {
			counter.set(counter.get() + 1);
			let result = if counter.get() == 1 {
				Err(crate::Error::admission(
					rooms_application::admission::Refusal::Throttled {
						class: rooms_application::admission::Class::Join,
						retry_ms: 60_000,
					},
					None,
				))
			} else {
				Ok(())
			};
			async move { result }
		});
		tokio::pin!(waiting);
		assert!(
			core::future::poll_fn(|cx| core::task::Poll::Ready(waiting.as_mut().poll(cx)))
				.await
				.is_pending()
		);
		assert_eq!(attempts.get(), 1);
		_retry.send_replace(1);
		assert!(waiting.await.unwrap().is_some());
		assert_eq!(attempts.get(), 2);
	}
	// The existing stage is the only retry owner. A changed exact selection
	// during its wait must prevent another attempt even without a stop signal.
	let attempts = Rc::new(Cell::new(0));
	let counter = attempts.clone();
	{
		let waiting = worker.stage(|| {
			counter.set(counter.get() + 1);
			async {
				Err::<(), _>(crate::Error::admission(
					rooms_application::admission::Refusal::Throttled {
						class: rooms_application::admission::Class::Join,
						retry_ms: 1,
					},
					None,
				))
			}
		});
		tokio::pin!(waiting);
		assert!(
			core::future::poll_fn(|cx| core::task::Poll::Ready(waiting.as_mut().poll(cx)))
				.await
				.is_pending()
		);
		current_intent.borrow_mut().conversations = Default::default();
		assert!(waiting.await.unwrap().is_none());
		assert_eq!(attempts.get(), 1, "selection removal dispatched a later attempt");
	}

	*current_intent.borrow_mut() = self::intent();
	let counter = attempts.clone();
	{
		let waiting = worker.stage(|| {
			counter.set(counter.get() + 1);
			async {
				Err::<(), _>(crate::Error::admission(
					rooms_application::admission::Refusal::Throttled {
						class: rooms_application::admission::Class::Join,
						retry_ms: 1,
					},
					None,
				))
			}
		});
		tokio::pin!(waiting);
		assert!(
			core::future::poll_fn(|cx| core::task::Poll::Ready(waiting.as_mut().poll(cx)))
				.await
				.is_pending()
		);
		_stop.send_replace(true);
		assert!(waiting.await.unwrap().is_none());
		assert_eq!(attempts.get(), 2, "cancellation dispatched a later attempt");
	}
	// A read that fails is no answer about the selection: it is published,
	// and the retry reads again.
	_stop.send_replace(false);
	worker.stopping.borrow_and_update();
	*current_intent.borrow_mut() = self::intent();
	assert!(worker.selection_holds().await.unwrap());
	current_intent.borrow_mut().conversations = Default::default();
	assert!(
		!worker.selection_holds().await.unwrap(),
		"the owner dropped the conversation"
	);
	*current_intent.borrow_mut() = self::intent();
	// A worker that was ready is ready again at the retry. One that was pending
	// or failed stays pending, as `Membership::retry` left it.
	for (earlier, ready_again) in [
		(Some(Err(crate::Error::busy("the caller's own failure"))), false),
		(Some(Ok(())), true),
	] {
		worker.ready.send_replace(earlier);
		refusing.set(true);
		let published = worker.ready.subscribe();
		let ready = worker.ready.clone();
		{
			let holding = worker.selection_holds();
			tokio::pin!(holding);
			assert!(
				core::future::poll_fn(|cx| core::task::Poll::Ready(holding.as_mut().poll(cx)))
					.await
					.is_pending(),
				"a failed owner read was taken for an answer"
			);
			assert!(
				matches!(&*published.borrow(), Some(Err(error)) if error.to_string().contains("the owner refused the read")),
				"the failed read was dropped: {:?}",
				published.borrow()
			);
			refusing.set(false);
			membership_retry(&ready, &_retry);
			assert!(holding.await.unwrap(), "the retry read the owner again");
		}
		assert!(
			if ready_again {
				matches!(&*published.borrow(), Some(Ok(())))
			} else {
				published.borrow().is_none()
			},
			"the retry left {:?}, ready again is {ready_again}",
			published.borrow()
		);
	}
	// A retry that follows a failed read of the access goes on, as one that
	// arrives while the worker waits does, without another workspace change.
	refusing.set(true);
	owner.state.changes.execution_changed();
	let ready = worker.ready.clone();
	{
		let changed = worker.changed();
		tokio::pin!(changed);
		assert!(
			core::future::poll_fn(|cx| core::task::Poll::Ready(changed.as_mut().poll(cx)))
				.await
				.is_pending(),
			"a failed access read was taken for an answer"
		);
		refusing.set(false);
		membership_retry(&ready, &_retry);
		assert!(
			tokio::time::timeout(std::time::Duration::from_secs(5), changed)
				.await
				.expect("the retry after a failed read did nothing")
				.unwrap(),
			"the retry did not go on"
		);
	}
	// A delivery inside the gap since the last loss reads nothing, and the
	// next delivery after the gap takes the resend.
	worker.ready.send_replace(Some(Ok(())));
	worker.preferences.unconfirmed.standing = true;
	worker.resends.released(0);
	refusing.set(true);
	for (gap_passed, resent) in [(false, false), (true, true)] {
		if gap_passed {
			worker.resends.reset();
		}
		hear.send_modify(|count| *count += 1);
		{
			let changed = worker.changed();
			tokio::pin!(changed);
			assert!(
				core::future::poll_fn(|cx| core::task::Poll::Ready(changed.as_mut().poll(cx)))
					.await
					.is_pending()
			);
		}
		assert_eq!(!worker.preferences.unconfirmed(), resent, "the resend was taken");
		assert_eq!(
			matches!(&*worker.ready.borrow(), Some(Err(_))),
			resent,
			"the delivery read the owner: {:?}",
			worker.ready.borrow()
		);
	}
	worker.installed = false;
	refusing.set(true);
	assert!(
		worker.selection_holds().await.unwrap(),
		"an uninstalled worker holds nothing to compare"
	);
	refusing.set(false);
	drop((worker, owner, source));
	host.close(glowcap::PendingWork::Cancel).await.unwrap();
}
