use super::*;
use crate::bot::{
	config::SessionScope,
	engine::{Ended, Left, Loop, Stage, finalizing, fixture},
	harness::Act,
};
use futures_util::{FutureExt, StreamExt};

#[tokio::test(start_paused = true)]
async fn a_shared_delivery_releases_its_lane_before_the_record_closes() {
	let mut parts = fixture::parts("bot-shared-closed-transcript-tail");
	parts.config.session_scope = SessionScope::Bot;
	let env = parts.env();
	let (stop, stopping) = watch::channel(false);
	let mut state = Loop::new(&env, stopping);
	let (feed, _, session) = hosted_feed(&parts.scratch).await;
	let (id, conversation) = (feed.id, feed.conversation.clone());
	let next = TurnId(id.0 + 1);
	feed.step(Step::of(Act::Prose("Applied during close".into())));
	env.feeds.borrow_mut().insert(id, Slot::Feed(Rc::new(feed)));
	state.lanes.resume(&conversation, id, Left::Delivering);
	state.lanes.resume(&conversation, next, Left::Waiting);

	let step = Ok(Next::Finished);
	let closing = finalizing::after_stage(&env, id, Stage::Deliver, &step).await;
	assert!(env.feed(id).is_none(), "the terminal record has one owner");
	state.ended(Ended {
		id,
		conversation: conversation.clone(),
		stage: Stage::Deliver,
		step,
		closing,
	});
	assert_eq!(state.lanes.next(), Some((conversation, next)));
	assert_eq!(state.finalizing.len(), 1);
	after_command(&env, id).await;
	assert_eq!(turns_transcript(&session).head().progress, Progress::Working);

	// The existing drain owns pending closes through shutdown. It still
	// publishes both the pending step and the record's closed state.
	state.drain(&stop).await;
	let transcript = turns_transcript(&session);
	assert_eq!(transcript.head().progress, Progress::Closed(Ending::Done));
	assert!(
		serde_json::to_string(&transcript)
			.unwrap()
			.contains("Applied during close")
	);
}

#[tokio::test(start_paused = true)]
async fn a_full_shared_close_queue_keeps_the_next_lane_until_its_close_finishes() {
	let mut parts = fixture::parts("bot-shared-full-transcript-tail");
	parts.config.session_scope = SessionScope::Bot;
	let env = parts.env();
	let (_stop, stopping) = watch::channel(false);
	let mut state = Loop::new(&env, stopping);
	let (feed, _, session) = hosted_feed(&parts.scratch).await;
	let (id, conversation) = (feed.id, feed.conversation.clone());
	let next = TurnId(id.0 + 1);
	env.feeds.borrow_mut().insert(id, Slot::Feed(Rc::new(feed)));
	state.lanes.resume(&conversation, id, Left::Delivering);
	state.lanes.resume(&conversation, next, Left::Waiting);
	for _ in 0..finalizing::MAX_CLOSING {
		state.finalizing.push(Box::pin(std::future::pending()));
	}
	std::fs::write(session.join("change-faults"), "stall\n").unwrap();

	let step = Ok(Next::Finished);
	let closing = finalizing::after_stage(&env, id, Stage::Deliver, &step).await;
	state.ended(Ended {
		id,
		conversation: conversation.clone(),
		stage: Stage::Deliver,
		step,
		closing,
	});
	assert_eq!(state.finalizing.len(), finalizing::MAX_CLOSING);
	assert!(
		state.turns.next().now_or_never().is_none(),
		"the final write is still outstanding"
	);
	assert!(state.lanes.next().is_none());

	let finished = state.turns.next().await.unwrap();
	state.ended(finished);
	assert_eq!(state.lanes.next(), Some((conversation, next)));
	assert_eq!(
		turns_transcript(&session).head().progress,
		Progress::Closed(Ending::Lost)
	);
}
