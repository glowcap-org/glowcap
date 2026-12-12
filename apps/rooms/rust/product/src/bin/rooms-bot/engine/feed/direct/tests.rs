use super::{publication::OFFER_RETRY_DELAY, *};
use crate::bot::harness::{Act, Ask, Step};
use crate::bot::rooms::RoomsErrorKind;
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
	ask_until(feed, run, now, now + Duration::from_secs(10))
}

fn ask_until(feed: &Feed, run: &DirectRun<'_>, now: Instant, hard: Instant) -> RequestedMove {
	feed.step(Step::of(Act::Ask {
		key: "question".into(),
		ask: Ask {
			asking: Asking::Question,
			prompt: "Choose?".into(),
			choices: vec!["Yes".into()],
			free_text: false,
		},
	}));
	run.opened("question", now, hard);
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
async fn a_moved_watch_remains_on_its_committed_route_until_the_runner_ends() {
	let root = Scratch::create("bot-direct-keep-watch");
	let feed = feed(&root);
	let (_answering, mut answers) = feed.answers();
	let mut run = feed.direct_run(|_, _| Ok(())).unwrap();
	let now = Instant::now();
	let request = ask(&feed, &run, now);
	let replacement = scope('b');
	let generation = NonZeroU64::new(2).unwrap();
	let control = {
		let mut state = feed.direct.borrow_mut();
		// The offer reached the holder before the replacement redeemed it.
		assert!(state.offer.take().is_some());
		state.question.as_ref().unwrap().control
	};
	assert_eq!(
		deliver(&feed, &mut run, now, false, repeat(&request), replacement.clone()).await,
		Ok(Settlement::Accepted(generation))
	);

	let answer = feed.answer(control, Reply::Decline).unwrap();
	run.retire_if(|_| true);
	assert!(feed.direct.borrow_mut().take_retirement().is_none());
	assert!(!feed.direct_recipient(&replacement, generation));
	assert!(matches!(
		feed.direct_command(false, repeat(&request), scope('c')),
		Err(DirectEnqueueError::Retired)
	));
	assert!(authorized(&feed, &replacement));
	assert!(!authorized(&feed, &scope('a')));
	assert!(!authorized(&feed, &scope('c')));
	answers
		.recv()
		.await
		.unwrap()
		.accepted
		.send(crate::bot::runner::AnswerDelivery::Sent)
		.unwrap();
	assert_eq!(answer.await.unwrap(), crate::bot::runner::AnswerDelivery::Sent);

	drop(run);
	let retired = feed.direct.borrow_mut().take_retirement().unwrap();
	assert_eq!(retired.scope, replacement);
	assert_eq!(retired.turn, request.turn);
	assert!(feed.direct.borrow_mut().take_retirement().is_none());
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

#[tokio::test(start_paused = true)]
async fn an_unacknowledged_direct_offer_can_retry_until_the_exact_question_settles() {
	use futures_util::FutureExt;

	let root = Scratch::create("bot-direct-offer-retry");
	let feed = feed(&root);
	let mut run = feed.direct_run(|_, _| Ok(())).unwrap();
	let now = Instant::now();
	let request = ask(&feed, &run, now);
	let offer = feed.direct.borrow_mut().offer.take().unwrap();
	let until = now + Duration::from_secs(1);
	let transient = RoomsError::new(RoomsErrorKind::Uncertain, "the peer did not reply");
	assert_eq!(
		feed.offer_retry_at(&offer, &transient, now, until),
		Some(now + OFFER_RETRY_DELAY)
	);
	assert_eq!(
		feed.offer_retry_at(&offer, &transient, now + Duration::from_secs(10), until),
		None
	);

	let (sent, reply) = oneshot::channel();
	let mut resend = Box::pin(feed.try_direct_offer(&offer, until, async { reply.await.unwrap() }));
	assert!(resend.as_mut().now_or_never().is_none());
	// A committed move proves custody even while the duplicate send awaits its reply.
	assert!(matches!(
		deliver(&feed, &mut run, now, false, repeat(&request), scope('b')).await,
		Ok(Settlement::Accepted(_))
	));
	assert_eq!(feed.offer_retry_at(&offer, &transient, now, until), None);
	drop(run);
	assert!(feed.direct.borrow_mut().take_retirement().is_none());
	sent.send(Ok(())).unwrap();
	assert!(matches!(resend.await, Some(Ok(()))));
	let retired = feed.direct.borrow_mut().take_retirement().unwrap();
	assert_eq!(retired.turn, request.turn);
	assert_eq!(retired.scope, scope('b'));
	assert!(feed.direct.borrow_mut().take_retirement().is_none());
	assert!(
		feed.try_direct_offer(&offer, until, async { panic!("a retired offer was sent") })
			.await
			.is_none()
	);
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

#[cfg(feature = "test-support")]
#[tokio::test(start_paused = true)]
async fn the_first_answer_opens_with_the_outcome_of_the_private_offer() {
	use super::super::tests::{hosted_feed, turns_transcript};
	use futures_util::FutureExt;
	use rooms_application::live::transcript::{Body, Content};

	for (retry, title) in [
		("ok", "Choose?"),
		(
			"refused",
			"Rooms could not confirm recovery. You can still answer here.",
		),
	] {
		let root = Scratch::create("bot-direct-offer-publication");
		let (mut feed, rooms, session) = hosted_feed(&root).await;
		original_route(&mut feed);
		let (_answering, mut answers) = feed.answers();
		let run = feed.direct_run(|_, _| Ok(())).unwrap();
		let faults = session.join("offer-direct-faults");
		std::fs::write(&faults, format!("unreachable\n{retry}\n")).unwrap();
		feed.asked("Earlier output", None);
		ask(&feed, &run, Instant::now());
		let (finish, done) = oneshot::channel::<()>();
		let mut pump = Box::pin(feed.pump(&rooms, async { done.await.unwrap() }));

		assert!(pump.as_mut().now_or_never().is_none());
		assert_eq!(std::fs::read_to_string(&faults).unwrap(), format!("{retry}\n"));
		let waiting = turns_transcript(&session);
		assert!(waiting.entries().iter().any(|entry| entry.title == "Earlier output"));
		assert!(
			!waiting
				.entries()
				.iter()
				.any(|entry| { matches!(entry.content, Content::Body(Body::Request(_))) })
		);

		tokio::time::advance(OFFER_RETRY_DELAY).await;
		assert!(pump.as_mut().now_or_never().is_none());
		assert!(std::fs::read_to_string(&faults).unwrap().is_empty());
		let published = turns_transcript(&session);
		let (entry, question) = published
			.entries()
			.iter()
			.find_map(|entry| match &entry.content {
				Content::Body(Body::Request(request)) => Some((entry, request)),
				_ => None,
			})
			.unwrap();
		assert_eq!(entry.title, title);
		assert_eq!(question.prompt, "Choose?");
		let control = question.control.as_ref().unwrap().reference;
		let receipt = feed.answer(control, Reply::Decline).unwrap();
		let answer = answers.try_recv().unwrap();
		answer.accepted.send(crate::bot::runner::AnswerDelivery::Sent).unwrap();
		assert_eq!(receipt.await.unwrap(), crate::bot::runner::AnswerDelivery::Sent);
		finish.send(()).unwrap();
		pump.await;
	}
}

#[cfg(feature = "test-support")]
#[tokio::test(start_paused = true)]
async fn a_stalled_recovery_offer_leaves_time_to_answer_in_the_original_dm() {
	use super::super::tests::{hosted_feed, turns_transcript};
	use futures_util::FutureExt;
	use rooms_application::live::transcript::{Body, Content};

	for (answer_window, optional_wait, remaining_faults) in [
		(Duration::from_secs(2), Duration::from_millis(500), "stall\n"),
		(Duration::from_secs(10), Duration::from_secs(1), ""),
	] {
		let root = Scratch::create("bot-direct-stalled-offer");
		let (mut feed, rooms, session) = hosted_feed(&root).await;
		original_route(&mut feed);
		let (_answering, mut answers) = feed.answers();
		let run = feed.direct_run(|_, _| Ok(())).unwrap();
		let now = Instant::now();
		ask_until(&feed, &run, now, now + answer_window);
		let faults = session.join("offer-direct-faults");
		std::fs::write(&faults, "stall\nstall\n").unwrap();
		let (finish, done) = oneshot::channel::<()>();
		let mut pump = Box::pin(feed.pump(&rooms, async { done.await.unwrap() }));

		assert!(pump.as_mut().now_or_never().is_none());
		assert_eq!(std::fs::read_to_string(&faults).unwrap(), "stall\n");
		// The original card cannot expose Answer before the offer has had
		// a chance to reach the reciprocal inbox.
		assert!(
			!turns_transcript(&session)
				.entries()
				.iter()
				.any(|entry| { matches!(entry.content, Content::Body(Body::Request(_))) })
		);
		for advance in [
			Duration::from_millis(500),
			OFFER_RETRY_DELAY,
			Duration::from_millis(200),
		] {
			if Instant::now() == now + optional_wait {
				break;
			}
			tokio::time::advance(advance).await;
			assert!(pump.as_mut().now_or_never().is_none());
		}
		let published = turns_transcript(&session);
		let (entry, request) = published
			.entries()
			.iter()
			.find_map(|entry| match &entry.content {
				Content::Body(Body::Request(request)) => Some((entry, request)),
				_ => None,
			})
			.expect("the optional recovery budget must leave a usable original Answer control");
		assert_eq!(
			entry.title,
			"Rooms could not confirm recovery. You can still answer here."
		);
		assert!(Instant::now() < now + answer_window);
		assert_eq!(std::fs::read_to_string(&faults).unwrap(), remaining_faults);
		let receipt = feed
			.answer(request.control.as_ref().unwrap().reference, Reply::Decline)
			.unwrap();
		answers
			.try_recv()
			.unwrap()
			.accepted
			.send(crate::bot::runner::AnswerDelivery::Sent)
			.unwrap();
		assert_eq!(receipt.await.unwrap(), crate::bot::runner::AnswerDelivery::Sent);
		finish.send(()).unwrap();
		pump.await;
	}
}

#[cfg(feature = "test-support")]
#[tokio::test(start_paused = true)]
async fn stopping_during_the_offer_retry_does_not_open_an_answer_or_retry() {
	use super::super::tests::{hosted_feed, turns_transcript};
	use futures_util::FutureExt;
	use rooms_application::live::transcript::{Body, Content};

	let root = Scratch::create("bot-direct-stop-offer");
	let (mut feed, rooms, session) = hosted_feed(&root).await;
	original_route(&mut feed);
	let run = feed.direct_run(|_, _| Ok(())).unwrap();
	ask(&feed, &run, Instant::now());
	let faults = session.join("offer-direct-faults");
	std::fs::write(&faults, "unreachable\nok\n").unwrap();
	let mut called_off = feed.called_off();
	let mut pump = Box::pin(feed.pump(&rooms, async move {
		let _run = run;
		called_off.changed().await.unwrap();
	}));

	assert!(pump.as_mut().now_or_never().is_none());
	assert_eq!(std::fs::read_to_string(&faults).unwrap(), "ok\n");
	feed.call_off(|_| Ok(())).unwrap();
	tokio::time::timeout(Duration::from_millis(1), pump).await.unwrap();
	feed.close(&rooms).await;
	assert_eq!(std::fs::read_to_string(&faults).unwrap(), "ok\n");
	let transcript = turns_transcript(&session);
	assert_eq!(
		transcript.head().progress,
		super::super::Progress::Closed(super::super::Ending::Stopped)
	);
	let calls = std::fs::read_to_string(session.join("calls.jsonl")).unwrap();
	let (status, ended, request) = calls
		.lines()
		.find_map(|line| {
			let call: serde_json::Value = serde_json::from_str(line).unwrap();
			if call["call"] != "change" {
				return None;
			}
			let change: TranscriptChange = serde_json::from_str(call["text"].as_str().unwrap()).unwrap();
			if let TranscriptChange::Open(entry) = change
				&& let Content::Body(Body::Request(request)) = entry.content
			{
				return Some((entry.status, entry.ended, request));
			}
			None
		})
		.unwrap();
	// The member can answer a public Question without an operator control
	// whenever it has yet to settle. The opening itself must be terminal.
	assert_eq!(status, rooms_application::live::transcript::Status::Declined);
	assert!(ended.is_some());
	assert!(request.answer.is_some());
	assert!(request.control.is_none());
}
