//! A harness that holds an exchange of messages: what is said while it works reaches it, and
//! the run ends when it has answered everything said.
use super::*;

/// Reads messages as `<id> <text>` lines, and says what its script writes:
/// `H:<id>` took a message, `A:<text>` is a step and an answer, `N:<id>`
/// finished answering that message, and `Z` finished every message taken.
struct Talk(&'static str);

/// Answers each message with its own text, and names it.
const ECHO: &str = "while read -r id text; do echo \"A:$text\"; echo \"N:$id\"; done";

impl Harness for Talk {
	fn name(&self) -> &'static str {
		"talk"
	}
	fn program(&self) -> std::ffi::OsString {
		"/bin/sh".into()
	}
	fn invocation(&self, turn: &Turn<'_>) -> Invocation {
		Invocation {
			program: "/bin/sh".into(),
			args: vec!["-c".into(), self.0.into()],
			env: Vec::new(),
			stdin: Stdin::Exchange {
				prompt: turn.prompt.into(),
				exchange: Box::new(crate::bot::harness::Messages::new("", |id, text| {
					format!("{id} {text}\n")
				})),
			},
			prepare: Vec::new(),
			resume: None,
		}
	}
	fn read(&self, line: &str) -> Vec<Signal> {
		match line.split_once(':') {
			Some(("H", id)) => vec![Signal::Taken(id.into())],
			Some(("A", text)) => vec![
				Signal::Step(Step::of(Act::Prose(text.into()))),
				Signal::Final(text.into()),
			],
			Some(("N", id)) => vec![Signal::Answered(Some(vec![id.into()]))],
			_ if line == "Z" => vec![Signal::Answered(None)],
			_ => Vec::new(),
		}
	}
	fn exit(&self, code: Option<i32>, stderr_tail: &str) -> Option<(FailureKind, String)> {
		(code != Some(0)).then(|| (FailureKind::Crash, stderr_tail.trim().to_owned()))
	}
}

/// Run `harness` asked `first`, with `sink` given each step, and the sender of
/// what is said to it.
async fn talk(harness: &Talk, said: mpsc::Receiver<String>, sink: &mut dyn FnMut(Step)) -> Ran {
	talk_for(harness, said, Duration::from_secs(20), sink).await
}

async fn talk_for(harness: &Talk, said: mpsc::Receiver<String>, deadline: Duration, sink: &mut dyn FnMut(Step)) -> Ran {
	let dirs = Dirs::new("bot-runner-said");
	let invocation = harness.invocation(&Turn {
		prompt: "first",
		..dummy_turn(&dirs.work)
	});
	let (_keep, mut shutdown) = watch::channel(false);
	let told = Told::new(said, None);
	run(harness, invocation, told, &dirs.place(), deadline, &mut shutdown, sink)
		.await
		.unwrap()
}

/// The answer to the first message is not the turn's answer while the second
/// stands unanswered, however the run ends.
#[tokio::test]
async fn a_run_that_ends_with_something_said_unanswered_has_no_answer() {
	let (say, said) = mpsc::channel(4);
	say.try_send("second".to_owned()).unwrap();
	let exits = Talk("read -r id text; echo \"A:$text\"; echo \"N:$id\"; read -r id text; echo gone >&2; exit 3");
	let ran = talk(&exits, said, &mut |_| {}).await;
	assert_eq!(ran.finish, Finish::Failed(FailureKind::Crash, "gone".into()));
	assert!(say.is_closed());

	let (say, said) = mpsc::channel(4);
	say.try_send("second".to_owned()).unwrap();
	let hangs = Talk("read -r id text; echo \"A:$text\"; echo \"N:$id\"; read -r id text; sleep 30");
	let ran = talk_for(&hangs, said, Duration::from_secs(2), &mut |_| {}).await;
	assert_eq!(ran.finish, Finish::TimedOut);
}

#[tokio::test]
async fn what_is_said_while_a_harness_works_reaches_it_and_its_answers_join_in_order() {
	let (say, said) = mpsc::channel(4);
	say.try_send("second".to_owned()).unwrap();
	let ran = talk(&Talk(ECHO), said, &mut |_| {}).await;
	assert_eq!(ran.finish, Finish::Answered("first\n\nsecond".into()));
	assert!(say.is_closed(), "a run that ended still takes what is said");
}

/// The harness has answered everything it was told when this arrives, so only
/// the check made as the run would end can say it.
#[tokio::test]
async fn what_is_said_as_the_last_answer_arrives_is_said_before_the_run_ends() {
	let (say, said) = mpsc::channel(4);
	let mut steps = 0;
	let ran = talk(&Talk(ECHO), said, &mut |_| {
		steps += 1;
		if steps == 1 {
			say.try_send("late".to_owned()).unwrap();
		}
	})
	.await;
	assert_eq!(ran.finish, Finish::Answered("first\n\nlate".into()));
	assert_eq!(steps, 2);
}

/// The second message is written before the harness finishes the first, and
/// the harness has not taken it by then. Its input stays open until it has.
#[tokio::test]
async fn a_harness_that_names_no_message_has_answered_the_ones_it_took() {
	const TAKES: &str = "read -r id text; echo \"H:$id\"; echo \"A:$text\"; echo Z";
	let (_say, said) = mpsc::channel(4);
	let ran = talk(&Talk(TAKES), said, &mut |_| {}).await;
	assert_eq!(ran.finish, Finish::Answered("first".into()));

	let (say, said) = mpsc::channel(4);
	say.try_send("second".to_owned()).unwrap();
	let twice = format!("{TAKES}; {TAKES}");
	let ran = talk(&Talk(twice.leak()), said, &mut |_| {}).await;
	assert_eq!(ran.finish, Finish::Answered("first\n\nsecond".into()));
}

#[tokio::test]
async fn a_harness_that_reads_its_prompt_alone_refuses_what_is_said_from_the_start() {
	let dirs = Dirs::new("bot-runner-unsaid");
	let harness = Script("echo T:one; echo F:one");
	let invocation = harness.invocation(&dummy_turn(&dirs.work));
	let (_keep, mut shutdown) = watch::channel(false);
	let (say, said) = mpsc::channel::<String>(4);
	let mut refused = None;
	let ran = run(
		&harness,
		invocation,
		Told::new(said, None),
		&dirs.place(),
		Duration::from_secs(20),
		&mut shutdown,
		&mut |_| refused = Some(say.is_closed()),
	)
	.await
	.unwrap();
	assert_eq!(ran.finish, Finish::Answered("one".into()));
	assert_eq!(refused, Some(true));
}
