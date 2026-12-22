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

/// A thread whose holder had read the agent's `answer` when the deadline's
/// cancel reached it: the answer comes first, then the word that a working
/// agent is not cancelled.
fn crossing(answer: &'static str) -> Live {
	let (commands, mut commanded) = mpsc::unbounded_channel();
	let (told, events) = Publisher::channel();
	let (_, reported) = watch::channel(Reported::default());
	let (ending, ended) = watch::channel(());
	let task = tokio::spawn(async move {
		let _ending = ending;
		while let Some(command) = commanded.recv().await {
			match command {
				Command::Cancel { only_waiting: true } => {
					told.tell(Event::Signals(vec![Signal::Final(answer.into())], None))
						.await;
					told.tell(Event::Uncancellable).await;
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

/// An agent can finish as the deadline passes, so its answer and the cancel
/// cross. The answer the holder read before it took the cancel is the turn's.
#[tokio::test]
async fn an_answer_that_crosses_the_deadlines_cancel_is_returned() {
	let (ran, live) = hear(None, Duration::from_millis(50), async |hearing| {
		turn::turn(crossing("crossed"), Fold::new(), None, hearing).await
	})
	.await;
	assert_eq!(answer(&ran), "crossed");
	assert!(live.is_none());
}

/// A line said to the turn and never taken leaves it unanswered, so an
/// answer that crosses the deadline's cancel is not the turn's.
#[tokio::test]
async fn an_answer_that_crosses_a_turn_cut_short_is_not_returned() {
	let (say, said) = mpsc::channel(1);
	say.try_send("and one more thing".into()).unwrap();
	let (_keep, mut shutdown) = watch::channel(false);
	let mut sink = |_| {};
	let hearing = Hearing {
		told: Told::new(said, None),
		deadline: Duration::from_millis(50),
		shutdown: &mut shutdown,
		sink: &mut sink,
	};
	let (ran, live) = turn::turn(crossing("crossed"), Fold::new(), None, hearing).await;
	assert_eq!(ran.finish, Finish::TimedOut);
	assert!(live.is_none());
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
