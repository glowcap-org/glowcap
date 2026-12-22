//! A turn's deadline: a turn that reaches it ends the process, and returns
//! the answer it already holds.
use super::*;

#[tokio::test]
async fn a_turn_past_its_deadline_ends_the_process() {
	let dirs = Dirs::new("bot-thread-deadline");
	let (_, live) = first(&dirs, "one").await;
	let (ran, live) = hear(None, Duration::from_millis(200), async |hearing| {
		resume(live.unwrap(), "wait".into(), hearing).await
	})
	.await
	.unwrap();
	assert_eq!(ran.finish, Finish::TimedOut);
	assert!(live.is_none());
	assert!(!dirs.recorded());
}

/// An agent can finish as the deadline passes, so its answer and the cancel
/// cross. The answer it wrote before it heard the cancel is the turn's.
#[tokio::test]
async fn an_answer_that_crosses_the_deadlines_cancel_is_returned() {
	let dirs = Dirs::new("bot-thread-deadline-crossed");
	let (_, live) = first(&dirs, "one").await;
	let (ran, live) = hear(None, Duration::from_millis(200), async |hearing| {
		resume(live.unwrap(), "answer-at-cancel:crossed".into(), hearing).await
	})
	.await
	.unwrap();
	assert!(answer(&ran).ends_with("crossed"), "{:?}", ran.finish);
	live.unwrap().close().await;
}

#[tokio::test]
async fn a_turn_at_its_deadline_with_an_answer_returns_it() {
	let dirs = Dirs::new("bot-thread-deadline-answered");
	let (_, live) = first(&dirs, "one").await;
	let (ran, _) = hear(None, Duration::from_millis(500), async |hearing| {
		resume(live.unwrap(), "held".into(), hearing).await
	})
	.await
	.unwrap();
	assert!(answer(&ran).ends_with(" held"), "{:?}", ran.finish);
}
