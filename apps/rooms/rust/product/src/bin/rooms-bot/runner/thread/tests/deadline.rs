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

/// A thread whose holder had read the agent's last step and its `answer`
/// when the deadline's cancel reached it. One that `settles` then says how
/// many lines said to it the agent took. One that does not says a working
/// agent is not cancelled.
fn crossing(answer: &'static str, settles: bool) -> Live {
	let (commands, mut commanded) = mpsc::unbounded_channel();
	let (told, events) = Publisher::channel();
	let (_, reported) = watch::channel(Reported::default());
	let (ending, ended) = watch::channel(());
	let task = tokio::spawn(async move {
		let _ending = ending;
		let mut taken = 0;
		while let Some(command) = commanded.recv().await {
			match command {
				Command::Say(_) => taken += 1,
				Command::Cancel { only_waiting: true } => {
					let step = Signal::Step(Step::of(Act::Prose("late".into())));
					told.tell(Event::Signals(vec![step, Signal::Final(answer.into())], None))
						.await;
					told.tell(if settles {
						Event::Settled { ready: true, taken }
					} else {
						Event::Uncancellable
					})
					.await;
				}
				Command::End => break,
				_ => {}
			}
		}
	});
	Live {
		commands,
		events,
		reported,
		task,
		ended,
	}
}

/// The turn of a `crossing` thread that a follow-up was said to, with how
/// many steps it showed.
async fn followed_up(settles: bool) -> (Ran, Option<Live>, usize) {
	let (say, said) = mpsc::channel(1);
	say.try_send("and one more thing".into()).unwrap();
	let (_keep, mut shutdown) = watch::channel(false);
	let mut steps = 0;
	let mut sink = |_| steps += 1;
	let hearing = Hearing {
		told: Told::new(said, None),
		deadline: Deadline::starting(Duration::from_millis(50)),
		shutdown: &mut shutdown,
		sink: &mut sink,
	};
	let (ran, live) = turn::turn(crossing("crossed", settles), Fold::new(), None, hearing).await;
	(ran, live, steps)
}

/// An agent can finish as the deadline passes, so its answer and the cancel
/// cross. The answer the holder read before it took the cancel is the turn's.
#[tokio::test]
async fn an_answer_that_crosses_the_deadlines_cancel_is_returned() {
	let (ran, live) = hear(None, Duration::from_millis(50), async |hearing| {
		turn::turn(crossing("crossed", false), Fold::new(), None, hearing).await
	})
	.await;
	assert_eq!(answer(&ran), "crossed");
	assert!(live.is_none());
}

/// A line said to the turn and never taken leaves it unanswered, so an
/// answer that crosses the deadline's cancel is not the turn's. The step
/// that crossed with it is still shown.
#[tokio::test]
async fn an_answer_that_crosses_a_turn_cut_short_is_not_returned() {
	let (ran, live, steps) = followed_up(false).await;
	assert_eq!(ran.finish, Finish::TimedOut);
	assert_eq!(steps, 1);
	assert!(live.is_none());
}

/// The thread's last word can say the agent took the follow-up, and then
/// the answer that crossed the cancel answers everything said.
#[tokio::test]
async fn an_answer_that_crosses_with_its_follow_up_taken_is_returned() {
	let (ran, live, steps) = followed_up(true).await;
	assert_eq!(answer(&ran), "crossed");
	assert_eq!(steps, 1);
	live.unwrap().close().await;
}

/// A thread whose agent shows `sign` `steps` times, once every `every`, and
/// then answers.
fn working(sign: fn() -> Signal, steps: usize, every: Duration) -> Live {
	showing(sign, steps, every, every)
}

/// A thread whose agent shows `sign` `steps` times, once every `every`, and
/// answers `last` after that.
fn showing(sign: fn() -> Signal, steps: usize, every: Duration, last: Duration) -> Live {
	let (commands, mut commanded) = mpsc::unbounded_channel();
	let (told, events) = Publisher::channel();
	let (_, reported) = watch::channel(Reported::default());
	let (ending, ended) = watch::channel(());
	let task = tokio::spawn(async move {
		let _ending = ending;
		for _ in 0..steps {
			tokio::time::sleep(every).await;
			told.tell(Event::Signals(vec![sign()], None)).await;
		}
		tokio::time::sleep(last).await;
		told.tell(Event::Signals(vec![Signal::Final("done".into())], None))
			.await;
		told.tell(Event::Settled { ready: true, taken: 0 }).await;
		while let Some(command) = commanded.recv().await {
			if matches!(command, Command::End) {
				break;
			}
		}
	});
	Live {
		commands,
		events,
		reported,
		task,
		ended,
	}
}

fn step() -> Signal {
	Signal::Step(Step::of(Act::Prose("still working".into())))
}

/// The deadline is a wait for the agent's next sign of work. A turn whose
/// signs each arrive inside it runs far past it and answers, whether they
/// are steps or work that shows a reader nothing new.
#[tokio::test(start_paused = true)]
async fn a_turn_that_keeps_showing_work_outlasts_the_wait() {
	for sign in [step, || Signal::Working] {
		let wait = Duration::from_secs(10);
		let began = Instant::now();
		let (ran, live) = hear(None, wait, async |hearing| {
			let live = working(sign, 20, Duration::from_secs(6));
			turn::turn(live, Fold::new(), None, hearing).await
		})
		.await;
		assert!(began.elapsed() > wait * 10, "the turn ran for many waits");
		assert_eq!(answer(&ran), "done");
		live.unwrap().close().await;
	}
}

/// An agent that holds the prompt behind other work has not started the
/// turn, so the wait for its work starts when it is free. A turn no reader
/// can stop still ends by its deadline.
#[tokio::test(start_paused = true)]
async fn a_turn_the_agent_holds_queued_waits_unless_no_reader_can_stop_it() {
	fn queued() -> Signal {
		Signal::Step(Step::of(Act::AgentAvailability { waiting: true }))
	}
	let wait = Duration::from_secs(10);
	let began = Instant::now();
	let (ran, live) = hear(None, wait, async |hearing| {
		let live = showing(queued, 1, Duration::from_secs(1), wait * 12);
		turn::turn(live, Fold::new(), None, hearing).await
	})
	.await;
	assert_eq!(answer(&ran), "done");
	assert!(began.elapsed() > wait * 10, "the turn waited many waits");
	live.unwrap().close().await;
	let (ran, _) = hear(None, wait, async |hearing| {
		hearing.deadline.hold();
		let live = showing(queued, 1, Duration::from_secs(1), wait * 12);
		turn::turn(live, Fold::new(), None, hearing).await
	})
	.await;
	assert_eq!(ran.finish, Finish::TimedOut);
}

/// A silence longer than the wait still ends the turn.
#[tokio::test(start_paused = true)]
async fn a_turn_that_falls_silent_is_stopped_after_the_wait() {
	let (ran, _) = hear(None, Duration::from_secs(10), async |hearing| {
		turn::turn(working(step, 3, Duration::from_secs(11)), Fold::new(), None, hearing).await
	})
	.await;
	assert_eq!(ran.finish, Finish::TimedOut);
}
