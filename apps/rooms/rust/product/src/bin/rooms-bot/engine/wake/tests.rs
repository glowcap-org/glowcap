use super::*;
use futures_util::FutureExt;

/// A finished turn's inbox stays while a write holds it, through as many of
/// the loop's waits as that takes, and goes soon after, which wakes the loop.
#[tokio::test]
async fn a_finished_turns_inbox_goes_once_its_writes_end() {
	let parts = super::super::fixture::parts("bot-wake-removal");
	let env = parts.env();
	let (_stop, stopped) = watch::channel(false);
	let mut state = Loop::new(&env, stopped);
	let (_shutdown, mut shutdown) = watch::channel(false);
	let (_checkins, mut checkins) = tokio::sync::mpsc::channel(1);
	let pace = ReadPace::new();
	let own = crate::bot::store::work_dir(parts.store.root(), "c1").join("inbox/3");
	std::fs::create_dir_all(&own).unwrap();
	let writing = crate::bot::inbox::hold(parts.store.root(), TurnId(3)).await.unwrap();
	parts.store.remove_inbox("c1", TurnId(3));
	let waiting = state.wake(&mut shutdown, &mut checkins, &pace).now_or_never();
	assert!(waiting.is_none(), "the loop woke while the write held the inbox");
	assert!(own.is_dir(), "the inbox went while a write held it");
	drop(writing);
	let removed = async { while !matches!(state.wake(&mut shutdown, &mut checkins, &pace).await.0, Woke::Removed) {} };
	timeout(Duration::from_secs(10), removed).await.unwrap();
	assert!(!own.exists());
}
