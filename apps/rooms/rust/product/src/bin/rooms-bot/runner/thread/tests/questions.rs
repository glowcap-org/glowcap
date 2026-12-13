//! Pending questions and the process that settles or declines them.
use super::*;
use crate::bot::runner::Answering;

#[tokio::test(start_paused = true)]
async fn a_late_operator_listing_takes_answers_during_the_active_prompt() {
	use crate::bot::runner::{OperatorListing, RequestedAnswer};
	let (commands, mut commanded) = mpsc::unbounded_channel();
	let (output, events) = Publisher::channel();
	let (_ended, ended) = watch::channel(());
	let live = Live {
		commands,
		events,
		reported: watch::channel(Reported::default()).1,
		task: tokio::spawn(async {}),
		ended,
	};
	let (listed, listing) = watch::channel(OperatorListing::Pending);
	let (answers, replied) = mpsc::channel(1);
	let (_keep, mut shutdown) = watch::channel(false);
	let (steps, mut recorded) = mpsc::unbounded_channel();
	let mut sink = |step| steps.send(step).unwrap();
	let hearing = Hearing {
		harness: &Agent,
		told: Told::new(mpsc::channel(1).1, None)
			.answered(replied, Answering::default(), REQUEST_WAIT)
			.listing(listing, false),
		deadline: REQUEST_WAIT + Duration::from_secs(10),
		shutdown: &mut shutdown,
		sink: &mut sink,
	};
	let exercise = async {
		output.tell(Event::Signals(vec![question("before")], None)).await;
		assert!(matches!(commanded.recv().await, Some(Command::Answer((key, None), None)) if key == "before"));
		assert!(matches!(recorded.recv().await.unwrap().act, Act::Ask { .. }));

		listed.send_replace(OperatorListing::Listed { restored: false });
		output.tell(Event::Signals(vec![question("after")], None)).await;
		assert!(matches!(recorded.recv().await.unwrap().act, Act::Ask { .. }));
		let (accepted, _receipt) = oneshot::channel();
		answers
			.send(RequestedAnswer {
				reply: ("after".into(), None),
				accepted,
			})
			.await
			.unwrap();
		assert!(matches!(commanded.recv().await, Some(Command::Answer((key, None), Some(_))) if key == "after"));
		output.tell(Event::Settled { ready: true, said: 0 }).await;
	};
	let ((_, kept), ()) = tokio::join!(turn::turn(live, Fold::new(false), None, hearing), async {
		tokio::time::timeout(Duration::from_secs(1), exercise).await.unwrap()
	});
	assert!(kept.is_some());
}

#[tokio::test(start_paused = true)]
async fn losing_the_restored_operator_declines_only_the_approval() {
	use crate::bot::runner::{OperatorListing, RequestedAnswer};
	let (commands, mut commanded) = mpsc::unbounded_channel();
	let (output, events) = Publisher::channel();
	let (_ended, ended) = watch::channel(());
	let live = Live {
		commands,
		events,
		reported: watch::channel(Reported::default()).1,
		task: tokio::spawn(async {}),
		ended,
	};
	let (listed, listing) = watch::channel(OperatorListing::Listed { restored: false });
	let (answers, replied) = mpsc::channel(1);
	let (_keep, mut shutdown) = watch::channel(false);
	let (steps, mut recorded) = mpsc::unbounded_channel();
	let mut sink = |step| steps.send(step).unwrap();
	let hearing = Hearing {
		harness: &Agent,
		told: Told::new(mpsc::channel(1).1, None)
			.answered(
				replied,
				Answering {
					questions: true,
					approvals: false,
				},
				REQUEST_WAIT,
			)
			.listing(listing, true),
		deadline: REQUEST_WAIT + Duration::from_secs(10),
		shutdown: &mut shutdown,
		sink: &mut sink,
	};
	let exercise = async {
		let approval = Signal::Step(Step::of(Act::Ask {
			key: "approval".into(),
			ask: crate::bot::harness::Ask {
				asking: Asking::Approval,
				prompt: "May I continue?".into(),
				choices: vec![],
				free_text: false,
			},
		}));
		output
			.tell(Event::Signals(vec![approval, question("question")], None))
			.await;
		for _ in 0..2 {
			assert!(matches!(recorded.recv().await.unwrap().act, Act::Ask { .. }));
		}
		listed.send_replace(OperatorListing::Restoring);
		tokio::task::yield_now().await;
		assert!(commanded.try_recv().is_err(), "the restoration still owns the wait");
		listed.send_replace(OperatorListing::Listed { restored: true });
		tokio::task::yield_now().await;
		assert!(commanded.try_recv().is_err(), "the restored view owns the wait");
		listed.send_replace(OperatorListing::Unavailable);
		assert!(matches!(commanded.recv().await, Some(Command::Answer((key, None), None)) if key == "approval"));
		let (accepted, _receipt) = oneshot::channel();
		answers
			.send(RequestedAnswer {
				reply: ("question".into(), None),
				accepted,
			})
			.await
			.unwrap();
		assert!(matches!(commanded.recv().await, Some(Command::Answer((key, None), Some(_))) if key == "question"));
		output.tell(Event::Settled { ready: true, said: 0 }).await;
	};
	let ((_, kept), _) = tokio::join!(turn::turn(live, Fold::new(false), None, hearing), async {
		tokio::time::timeout(Duration::from_secs(1), exercise).await.unwrap()
	});
	assert!(kept.is_some());
}

#[tokio::test(start_paused = true)]
async fn a_dead_answer_route_ends_only_a_turn_with_an_inaccessible_request() {
	use crate::bot::runner::RequestedAnswer;
	for answer_first in [false, true] {
		let (commands, mut commanded) = mpsc::unbounded_channel();
		let (output, events) = Publisher::channel();
		let (_ended, ended) = watch::channel(());
		let live = Live {
			commands,
			events,
			reported: watch::channel(Reported::default()).1,
			task: tokio::spawn(async {}),
			ended,
		};
		let (answers, replied) = mpsc::channel(1);
		let (_keep, mut shutdown) = watch::channel(false);
		let (steps, mut recorded) = mpsc::unbounded_channel();
		let mut sink = |step| steps.send(step).unwrap();
		let hearing = Hearing {
			harness: &Agent,
			told: Told::new(mpsc::channel(1).1, None).answered(
				replied,
				Answering {
					questions: true,
					approvals: false,
				},
				REQUEST_WAIT,
			),
			deadline: REQUEST_WAIT + Duration::from_secs(10),
			shutdown: &mut shutdown,
			sink: &mut sink,
		};
		let exercise = async {
			output.tell(Event::Signals(vec![question("q1")], None)).await;
			assert!(matches!(recorded.recv().await.unwrap().act, Act::Ask { .. }));
			let (accepted, receipt) = oneshot::channel();
			if answer_first {
				answers
					.send(RequestedAnswer {
						reply: ("q1".into(), None),
						accepted,
					})
					.await
					.unwrap();
			}
			drop(answers);
			if answer_first {
				let Some(Command::Answer((key, None), Some(settled))) = commanded.recv().await else {
					panic!("the accepted answer was dropped when the route closed");
				};
				assert_eq!(key, "q1");
				let step = Signal::Step(Step::of(Act::Settled { key, answer: None }));
				output
					.tell(Event::Signals(vec![step], Some((settled, AnswerDelivery::Sent))))
					.await;
				assert_eq!(receipt.await.unwrap(), AnswerDelivery::Sent);
				output.tell(Event::Signals(vec![question("q2")], None)).await;
			}
			assert!(matches!(
				commanded.recv().await,
				Some(Command::Cancel { only_waiting: false })
			));
			output.tell(Event::Settled { ready: true, said: 0 }).await;
		};
		let ((ran, kept), ()) = tokio::join!(turn::turn(live, Fold::new(false), None, hearing), async {
			tokio::time::timeout(Duration::from_secs(1), exercise).await.unwrap()
		});
		assert_eq!(ran.finish, Finish::RequestsUnavailable);
		assert!(kept.is_some(), "the settled provider can take the next turn");
	}
}

#[tokio::test(start_paused = true)]
async fn a_healthy_feed_that_cannot_place_the_question_releases_the_agent() {
	use crate::bot::record::{Places, Record};
	use rooms_application::live::transcript::{MAX_ANSWER_BYTES, MAX_BODY_BYTES, MAX_BYTES};
	use std::cell::RefCell;

	let (commands, mut commanded) = mpsc::unbounded_channel();
	let (output, events) = Publisher::channel();
	let (_ended, ended) = watch::channel(());
	let live = Live {
		commands,
		events,
		reported: watch::channel(Reported::default()).1,
		task: tokio::spawn(async {}),
		ended,
	};
	let places = Places {
		workdir: "/work".into(),
		home: "/bot".into(),
		inbox: None,
	};
	let record = RefCell::new(Record::new("Turn", "agent", ("Hi", None), places, Vec::new()).unwrap());
	let accepts_answer_to = |key: &str| record.borrow().accepts_answer_to(key);
	let mut sink = |step| {
		let mut record = record.borrow_mut();
		record.step(step, false, 0);
		drop(record.take());
	};
	let (_answers, replied) = mpsc::channel(1);
	let (_keep, mut shutdown) = watch::channel(false);
	let hearing = Hearing {
		harness: &Agent,
		told: Told::new(mpsc::channel(1).1, None)
			.answered(
				replied,
				Answering {
					questions: true,
					approvals: false,
				},
				REQUEST_WAIT,
			)
			.checking_requests(&accepts_answer_to),
		deadline: REQUEST_WAIT + Duration::from_secs(10),
		shutdown: &mut shutdown,
		sink: &mut sink,
	};
	let capacity = MAX_BYTES / MAX_BODY_BYTES;
	let exercise = async {
		for number in 0..=capacity {
			let ask = Ask {
				asking: Asking::Question,
				prompt: "x".repeat(MAX_BODY_BYTES - MAX_ANSWER_BYTES),
				choices: Vec::new(),
				free_text: true,
			};
			let question = Signal::Step(Step::of(Act::Ask {
				key: number.to_string(),
				ask,
			}));
			output.tell(Event::Signals(vec![question], None)).await;
		}
		assert!(matches!(
			commanded.recv().await,
			Some(Command::Cancel { only_waiting: false })
		));
		output.tell(Event::Settled { ready: true, said: 0 }).await;
	};
	let ((ran, kept), ()) = tokio::join!(turn::turn(live, Fold::new(false), None, hearing), async {
		tokio::time::timeout(Duration::from_secs(1), exercise).await.unwrap()
	});
	assert_eq!(ran.finish, Finish::RequestsUnavailable);
	assert!(kept.is_some());
	for number in 0..capacity {
		assert!(accepts_answer_to(&number.to_string()));
	}
	assert!(!accepts_answer_to(&capacity.to_string()));
}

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
	let mut steps = Vec::new();
	let mut sink = |step: Step| steps.push(step.act);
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
	assert!(steps.contains(&Act::QuestionStatus(QuestionStatus::Expired)));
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

#[tokio::test(start_paused = true)]
async fn a_missed_return_cannot_expire_a_question_and_a_later_absence_declines_once() {
	use crate::bot::runner::{AskerPresence, AskerWatch, RequestedAnswer};
	let (commands, mut commanded) = mpsc::unbounded_channel();
	let (output, events) = Publisher::channel();
	let (_ended, ended) = watch::channel(());
	let live = Live {
		commands,
		events,
		reported: watch::channel(Reported::default()).1,
		task: tokio::spawn(async {}),
		ended,
	};
	let (observed, changes) = watch::channel(AskerPresence::Online);
	let (checks, mut asked) = mpsc::channel(2);
	let (answers, replied) = mpsc::channel(2);
	let (_keep, mut shutdown) = watch::channel(false);
	let (steps, mut recorded) = mpsc::unbounded_channel();
	let mut sink = |step| steps.send(step).unwrap();
	let hearing = Hearing {
		harness: &Agent,
		told: Told::new(mpsc::channel(1).1, None)
			.answered(
				replied,
				Answering {
					questions: true,
					approvals: false,
				},
				REQUEST_WAIT,
			)
			.observing(|| {
				Some(AskerWatch {
					checks: checks.clone(),
					changes: changes.clone(),
				})
			}),
		deadline: REQUEST_WAIT + Duration::from_secs(10),
		shutdown: &mut shutdown,
		sink: &mut sink,
	};
	let mut running = std::pin::pin!(turn::turn(live, Fold::new(false), None, hearing));
	macro_rules! while_running {
		($next:expr) => {
			tokio::select! {
				biased;
				_ = &mut running => panic!("the turn ended before settling its question"),
				value = $next => value,
			}
		};
	}
	output.tell(Event::Signals(vec![question("q1")], None)).await;
	assert!(matches!(while_running!(recorded.recv()).unwrap().act, Act::Ask { .. }));
	observed.send_replace(AskerPresence::Offline(1));
	assert_eq!(
		while_running!(recorded.recv()).unwrap().act,
		Act::QuestionStatus(QuestionStatus::WaitingForAsker)
	);

	// The asker returns before the deadline. Drop the corresponding activity
	// edge, so only the fresh query at expiry can see their return.
	tokio::time::advance(Duration::from_secs(59)).await;
	assert!(matches!(asked.try_recv(), Err(mpsc::error::TryRecvError::Empty)));
	tokio::time::advance(Duration::from_secs(1)).await;
	while_running!(asked.recv())
		.unwrap()
		.send(AskerPresence::Online)
		.unwrap();
	assert_eq!(
		while_running!(recorded.recv()).unwrap().act,
		Act::QuestionStatus(QuestionStatus::AskerReturned)
	);
	assert!(matches!(commanded.try_recv(), Err(mpsc::error::TryRecvError::Empty)));

	observed.send_replace(AskerPresence::Offline(2));
	assert_eq!(
		while_running!(recorded.recv()).unwrap().act,
		Act::QuestionStatus(QuestionStatus::WaitingForAsker)
	);
	tokio::time::advance(Duration::from_secs(60)).await;
	while_running!(asked.recv())
		.unwrap()
		.send(AskerPresence::Offline(2))
		.unwrap();
	assert!(matches!(while_running!(commanded.recv()), Some(Command::Answer((key, None), None)) if key == "q1"));
	assert_eq!(
		while_running!(recorded.recv()).unwrap().act,
		Act::QuestionStatus(QuestionStatus::AskerDidNotReturn)
	);
	let (accepted, result) = oneshot::channel();
	answers
		.try_send(RequestedAnswer {
			reply: ("q1".into(), None),
			accepted,
		})
		.ok()
		.unwrap();
	assert_eq!(while_running!(result).unwrap(), AnswerDelivery::Settled);
	assert!(matches!(commanded.try_recv(), Err(mpsc::error::TryRecvError::Empty)));
	output.tell(Event::Settled { ready: true, said: 0 }).await;
	let (_, kept) = running.await;
	assert!(kept.is_some());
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
