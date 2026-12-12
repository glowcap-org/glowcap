//! Pending questions and the process that settles or declines them.
use super::*;
use crate::bot::runner::Answering;

#[tokio::test]
async fn a_question_nobody_answers_is_declined_when_its_wait_ends() {
	let dirs = Dirs::new("bot-thread-unanswered");
	let wait = Duration::from_millis(200);
	let (_keep, mut shutdown) = watch::channel(false);
	let place = dirs.place();
	let opened = open(invocation(&dirs, "ask"), THREAD_IDLE, &place, &mut shutdown)
		.unwrap()
		.ok()
		.unwrap();
	let (_replies, replied) = mpsc::channel(1);
	let answering = Answering {
		questions: true,
		approvals: false,
	};
	let mut sink = |_| {};
	let hearing = Hearing {
		harness: &Agent,
		told: Told::new(mpsc::channel(1).1, None).answered(replied, answering, wait),
		deadline: LONG,
		shutdown: &mut shutdown,
		sink: &mut sink,
	};
	let started = Instant::now();
	let (ran, live) = opened.first(hearing).await;
	assert!(answer(&ran).ends_with(" declined"), "{:?}", ran.finish);
	assert!(
		started.elapsed() < LONG / 2,
		"the question waited for the turn's deadline"
	);
	live.unwrap().close().await;
}

#[tokio::test]
async fn a_settled_agent_refuses_an_answer_instead_of_acknowledging_the_command() {
	let dirs = Dirs::new("bot-thread-settled-answer");
	let (_, live) = first(&dirs, "finished").await;
	let live = live.unwrap();
	let (receipt, accepted) = oneshot::channel();
	live.send(Command::Answer(("q1".into(), None), Some(receipt)));
	assert_eq!(accepted.await.unwrap(), AnswerDelivery::Settled);
	live.close().await;
}

#[tokio::test]
async fn a_stop_cannot_acknowledge_an_answer_the_turn_did_not_record() {
	let (commands, _commanded) = mpsc::unbounded_channel();
	let (output, events) = Publisher::channel();
	let (_ended, ended) = watch::channel(());
	let live = Live {
		commands,
		events,
		reported: watch::channel(Reported::default()).1,
		task: tokio::spawn(async {}),
		ended,
	};
	let (receipt, result) = oneshot::channel();
	let (recorded, writing) = output.answer().await.unwrap();
	recorded
		.send(Event::Signals(
			vec![Signal::Step(Step::of(Act::Settled {
				key: "q1".into(),
				answer: None,
			}))],
			Some((receipt, AnswerDelivery::Sent)),
		))
		.ok()
		.unwrap();
	drop(writing);
	output.tell(Event::Settled { ready: true, said: 0 }).await;
	let (_stop, called_off) = watch::channel(true);
	let (_keep, mut shutdown) = watch::channel(false);
	let mut sink = |_| panic!("a stopped turn must not record a later answer");
	let hearing = Hearing {
		harness: &Agent,
		told: Told::new(mpsc::channel(1).1, Some(called_off)),
		deadline: LONG,
		shutdown: &mut shutdown,
		sink: &mut sink,
	};
	let (ran, _) = turn::turn(live, Fold::new(false), None, hearing).await;
	assert_eq!(ran.finish, Finish::CalledOff);
	assert!(result.await.is_err());
}

#[tokio::test]
async fn a_request_made_between_turns_is_declined() {
	let dirs = Dirs::new("bot-thread-own-request");
	let (ran, live) = first(&dirs, "own").await;
	assert!(answer(&ran).ends_with(" own"));
	let answers = dirs.work.join("answers");
	let started = Instant::now();
	while std::fs::read_to_string(&answers).map_or(true, |answers| !answers.contains("declined")) {
		assert!(
			started.elapsed() < LONG,
			"the request made between turns was never declined"
		);
		tokio::time::sleep(Duration::from_millis(10)).await;
	}
	live.unwrap().close().await;
}

#[tokio::test]
async fn an_oversized_request_is_answered_and_the_turn_goes_on() {
	let dirs = Dirs::new("bot-thread-oversized");
	let place = dirs.place();
	let (_keep, mut shutdown) = watch::channel(false);
	let opened = open(invocation(&dirs, "big"), THREAD_IDLE, &place, &mut shutdown)
		.unwrap()
		.ok()
		.unwrap();
	let (ran, live) = hear(None, Duration::from_secs(10), async |hearing| {
		opened.first(hearing).await
	})
	.await;
	assert!(answer(&ran).ends_with(" skipped 7"), "{:?}", ran.finish);
	live.unwrap().close().await;
}
