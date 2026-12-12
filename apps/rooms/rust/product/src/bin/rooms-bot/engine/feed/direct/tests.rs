use super::*;
use crate::bot::harness::{Act, Ask, Step};
use rooms_application::{content::session::records::continuation::AttemptId, live::transcript::Reply};
use rooms_testing::scratch::Scratch;
use serde_json::json;
use std::{cell::Cell, time::Duration};

fn scope(route: char) -> Scope {
	serde_json::from_value(json!({
		"kind": "direct",
		"grant": "8".repeat(64),
		"conversation": format!("direct-{route}"),
		"target": route.to_string().repeat(64),
	}))
	.unwrap()
}

fn feed(root: &Scratch) -> Feed {
	let mut feed = super::super::tests::feeding(root);
	original_route(&mut feed);
	feed
}

fn original_route(feed: &mut Feed) {
	let scope = scope('a');
	feed.conversation = ConversationId::new(scope.conversation());
	feed.askers.push(super::super::Asker {
		scope: Some(scope.clone()),
		from: None,
		author: None,
	});
	feed.direct.get_mut().origin = Some(Origin {
		scope,
		prompt: LineId::new(1).unwrap(),
	});
}

fn ask(feed: &Feed, run: &DirectRun<'_>, now: Instant) -> RequestedMove {
	feed.step(Step::of(Act::Ask {
		key: "question".into(),
		ask: Ask {
			asking: Asking::Question,
			prompt: "Choose?".into(),
			choices: vec!["Yes".into()],
			free_text: false,
		},
	}));
	run.opened("question", now, now + Duration::from_secs(10));
	let state = feed.direct.borrow();
	let offer = state.offer.as_ref().unwrap();
	RequestedMove {
		turn: offer.turn,
		attempt: AttemptId {
			generation: NonZeroU64::MIN,
			ordinal: NonZeroU64::MIN,
		},
		predecessor: offer.secret.clone(),
		successor: Secret::new([7; 32]).unwrap(),
	}
}

fn authorized(feed: &Feed, scope: &Scope) -> bool {
	feed.acts_in(&ConversationId::new(scope.conversation()))
		&& feed.asked_by(Asker {
			scope: Some(scope),
			from: None,
			author: None,
		})
}

fn repeat(request: &RequestedMove) -> RequestedMove {
	RequestedMove {
		turn: request.turn,
		attempt: request.attempt,
		predecessor: request.predecessor.clone(),
		successor: request.successor.clone(),
	}
}

async fn deliver(
	feed: &Feed,
	run: &mut DirectRun<'_>,
	now: Instant,
	verify: bool,
	request: RequestedMove,
	destination: Scope,
) -> DirectReceipt {
	let receipt = feed.direct_command(verify, request, destination).unwrap();
	let command = DirectRun::next(Some(run)).await;
	run.settle(command, now, |key| key == "question");
	receipt.await.unwrap()
}

#[tokio::test]
async fn an_answer_claim_retires_the_move_before_the_writer_accepts_it() {
	let root = Scratch::create("bot-direct-claim");
	let feed = feed(&root);
	let (_answering, mut answers) = feed.answers();
	let mut run = feed.direct_run(|_, _| panic!("a claimed answer was moved")).unwrap();
	let now = Instant::now();
	let request = ask(&feed, &run, now);
	let control = feed.direct.borrow().question.as_ref().unwrap().control;
	let receipt = feed.direct_command(false, request, scope('b')).unwrap();
	let answer = feed.answer(control, Reply::Decline).unwrap();
	let command = DirectRun::next(Some(&mut run)).await;
	assert!(!run.settle(command, now, |key| key == "question"));
	assert_eq!(receipt.await.unwrap(), Ok(Settlement::Retired));
	assert!(authorized(&feed, &scope('a')));
	assert!(!authorized(&feed, &scope('b')));
	answers
		.recv()
		.await
		.unwrap()
		.accepted
		.send(crate::bot::runner::AnswerDelivery::Sent)
		.unwrap();
	assert_eq!(answer.await.unwrap(), crate::bot::runner::AnswerDelivery::Sent);
}

#[tokio::test]
async fn an_exact_replay_recovers_the_receipt_without_another_route_write() {
	let root = Scratch::create("bot-direct-replay");
	let feed = feed(&root);
	let writes = Cell::new(0);
	let replacement = scope('b');
	let mut run = feed
		.direct_run(|turn, scope| {
			assert_eq!(turn, feed.id);
			assert_eq!(scope, replacement);
			writes.set(writes.get() + 1);
			Ok(())
		})
		.unwrap();
	let now = Instant::now();
	let request = ask(&feed, &run, now);
	let generation = NonZeroU64::new(2).unwrap();
	for verify in [false, false, true] {
		let destination = if verify { scope('c') } else { replacement.clone() };
		let result = deliver(&feed, &mut run, now, verify, repeat(&request), destination).await;
		assert_eq!(result, Ok(Settlement::Accepted(generation)));
		assert_eq!(writes.get(), 1);
		assert!(!authorized(&feed, &scope('a')));
		assert!(authorized(&feed, &replacement));
		assert!(feed.direct_recipient(&replacement, generation));
	}
	assert_eq!(
		deliver(&feed, &mut run, now, false, request, scope('c')).await,
		Err(DirectRefused)
	);
}

#[tokio::test]
async fn an_uncertain_route_write_retires_the_turn_and_keeps_either_route_from_acting() {
	let root = Scratch::create("bot-direct-writing");
	let feed = feed(&root);
	let mut run = feed
		.direct_run(|_, _| Err(Error::state("turns.json", "the write is uncertain")))
		.unwrap();
	let now = Instant::now();
	let request = ask(&feed, &run, now);
	let result = deliver(&feed, &mut run, now, false, request, scope('b')).await;
	assert_eq!(result, Ok(Settlement::Retired));
	assert!(feed.direct_authority_lost());
	assert!(!authorized(&feed, &scope('a')));
	assert!(!authorized(&feed, &scope('b')));
}

#[cfg(feature = "test-support")]
#[tokio::test(start_paused = true)]
async fn a_moved_transcript_clears_its_original_thread_after_an_in_flight_write() {
	use super::super::tests::{hosted_feed, turns_transcript};
	use crate::bot::record::Out;
	use futures_util::FutureExt;
	use rooms_application::agents::thread::Thread;

	let root = Scratch::create("bot-direct-thread-move");
	let (mut feed, rooms, session) = hosted_feed(&root).await;
	original_route(&mut feed);
	let original = rooms
		.open(&Thread::new("Agent".into(), None).unwrap(), None)
		.await
		.unwrap();
	feed.thread(&rooms, original).await;
	let first = feed.next().unwrap();
	assert!(matches!(&first, Out::Own(TranscriptChange::Within(Some(_)))));
	feed.send(&rooms, &first).await.unwrap();
	assert!(turns_transcript(&session).head().within.is_some());

	feed.thread(&rooms, original).await;
	let queued = feed.next().unwrap();
	assert!(matches!(&queued, Out::Own(TranscriptChange::Within(Some(_)))));
	std::fs::write(session.join("change-faults"), "stall\n").unwrap();
	let mut writing = Box::pin(feed.send(&rooms, &queued));
	assert!(writing.as_mut().now_or_never().is_none());
	let mut run = feed.direct_run(|_, _| Ok(())).unwrap();
	let now = Instant::now();
	let request = ask(&feed, &run, now);
	assert!(matches!(
		deliver(&feed, &mut run, now, false, request, scope('b')).await,
		Ok(Settlement::Accepted(_))
	));

	let mut clearing = Box::pin(feed.detach_thread(&rooms));
	assert!(clearing.as_mut().now_or_never().is_none());
	assert!(turns_transcript(&session).head().within.is_some());
	writing.await.unwrap();
	clearing.await.unwrap();
	assert!(turns_transcript(&session).head().within.is_none());

	feed.send(&rooms, &queued).await.unwrap();
	feed.thread(&rooms, original).await;
	assert!(turns_transcript(&session).head().within.is_none());
	assert!(feed.inner.borrow().record.transcript().head().within.is_none());
}
