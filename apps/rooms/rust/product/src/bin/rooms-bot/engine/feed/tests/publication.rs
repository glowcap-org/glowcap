//! Publishing and recovering the operator link across turn changes.
use super::*;
use crate::bot::runner::OperatorListing;
#[cfg(feature = "test-support")]
use crate::bot::{
	config::SessionScope,
	engine::{fixture, operator, shown_threads},
};
#[cfg(feature = "test-support")]
use futures_util::FutureExt as _;

#[test]
fn operator_listing_never_adds_approval_authority_to_members() {
	let root = Scratch::create("bot-feed-listed");
	let feed = feeding(&root);
	let (unlisted, _) = feed.answers();
	assert!(unlisted.questions && !unlisted.approvals, "{unlisted:?}");
	assert_eq!(feed.listing(), OperatorListing::Pending);
	feed.listed();
	let (listed, _) = feed.answers();
	assert_eq!(listed, unlisted);
	assert_eq!(feed.listing(), OperatorListing::Listed { restored: false });
}

#[cfg(feature = "test-support")]
#[tokio::test]
async fn an_idle_operator_link_recovers_when_removing_the_last_turn_fails() {
	let mut parts = fixture::parts("bot-operator-idle");
	parts.config.session_scope = SessionScope::Bot;
	std::fs::write(parts.scratch.join("session/hosting"), "").unwrap();
	let env = parts.env();
	let mut feed = feeding(&parts.scratch);
	let record = feed.inner.borrow().record.transcript().clone();
	feed.handle = env.rooms.open(&record, None).await.unwrap();
	env.operator.connected(Some(feed.handle.connection));
	let mut publishing = std::pin::pin!(operator::run(&env, std::future::pending()));
	assert!(publishing.as_mut().now_or_never().is_none());
	let path = parts.store.root().join(operator::LINK);
	let original = std::fs::read(&path).unwrap();
	assert!(operator::list(&env, feed.id, &feed).await);
	std::fs::write(parts.scratch.join("session/bot-change-faults"), "unreachable\n").unwrap();
	std::fs::remove_file(&path).unwrap();
	env.operator.changed();
	assert!(publishing.as_mut().now_or_never().is_none());
	assert_eq!(std::fs::read(path).unwrap(), original);
}

#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_failed_operator_mutation_restores_the_earlier_turn_after_withdrawal() {
	let mut parts = fixture::parts("bot-operator-restore");
	parts.config.session_scope = SessionScope::Bot;
	std::fs::write(parts.scratch.join("session/hosting"), "").unwrap();
	let env = parts.env();
	let mut first = feeding(&parts.scratch);
	let first_record = first.inner.borrow().record.transcript().clone();
	first.handle = env.rooms.open(&first_record, None).await.unwrap();
	let first = Rc::new(first);
	let mut other = feeding(&parts.scratch);
	other.id = TurnId(2);
	other.handle = env.rooms.open(&first_record, None).await.unwrap();
	env.feeds.borrow_mut().insert(first.id, Slot::Feed(first.clone()));
	assert!(operator::list(&env, first.id, &first).await);
	let original_link = std::fs::read(parts.store.root().join(operator::LINK)).unwrap();

	let change_faults = parts.scratch.join("session/bot-change-faults");
	std::fs::write(&change_faults, "unreachable\n").unwrap();
	std::fs::write(parts.scratch.join("session/withdraw-faults"), "unreachable\n").unwrap();
	assert!(!operator::list(&env, other.id, &other).await);
	assert_eq!(first.listing(), OperatorListing::Restoring);

	let mut listing = first.operator_listing();
	let (finished, ending) = oneshot::channel();
	let mut publishing = std::pin::pin!(operator::run(&env, async { ending.await.unwrap() }));
	env.operator.changed();
	assert!(publishing.as_mut().now_or_never().is_none());
	assert_eq!(first.listing(), OperatorListing::Restoring);
	tokio::time::timeout(Duration::from_secs(2), async {
		tokio::join!(
			publishing,
			shown_threads::run(&env, async {
				listing
					.wait_for(|state| matches!(state, OperatorListing::Listed { restored: true }))
					.await
					.unwrap();
				finished.send(()).unwrap();
			}),
		);
	})
	.await
	.unwrap();
	assert_eq!(
		std::fs::read(parts.store.root().join(operator::LINK)).unwrap(),
		original_link
	);

	assert!(operator::list(&env, other.id, &other).await);
	std::fs::write(change_faults, "unreachable\n").unwrap();
	operator::done(&env, other.id).await;
	assert_eq!(first.listing(), OperatorListing::Unavailable);
}
