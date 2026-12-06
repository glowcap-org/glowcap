//! A thread held over a real process across turns: the next turn reuses the
//! process, Stop leaves it running, what it reports of itself is kept between
//! turns, and it ends by its own exit, a deadline, closing, waiting idle past
//! its bound, or the table's bound.
use super::parked::Holder;
use super::*;
use crate::bot::{
	harness::{Ask, Asking, Exchanged, FailureKind, Prepare, Skipped},
	rooms::ConversationId,
	runner::Answering,
};
use rooms_application::agents::thread::{Change, Context, Set, SetValue};
use rooms_testing::scratch::Scratch;

/// A shell agent that answers `P:<text>` with `F:<its pid> <text>`, waits on
/// `P:wait` until `C`, exits 3 on `P:die`, answers `X` with `closed`, and
/// takes `S:<n>` by reporting that it uses `n` of its context, then `A`. On
/// `P:ask` it asks a question with `Q` and answers with what `R:` gives it.
/// On `P:own` it answers, then asks a request of its own with `O`. Each `R:`
/// it takes is appended to `answers`. On `P:big` it asks request 7 in a line
/// longer than the runner reads.
const AGENT: &str = r#"while read -r line; do
case "$line" in
S:*) echo "U:${line#S:}"; echo A ;;
P:wait) ;;
P:ask) echo Q ;;
R:*) echo "${line#R:}" >> answers; echo "F:$$ ${line#R:}" ;;
P:die) echo boom >&2; exit 3 ;;
P:own) echo "F:$$ own"; echo O ;;
P:big) printf '{"id":7,"method":"ask","params":"'; head -c 4194400 /dev/zero | tr '\0' x; printf '"}\n' ;;
P:*) echo "F:$$ ${line#P:}" ;;
C) echo cancelled ;;
X) echo closed ;;
esac
done"#;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Stage {
	Idle,
	Turn,
	Cancelling,
	Closing,
	Done,
}

/// The question the shell agent asks, by `key`.
fn question(key: &str) -> Signal {
	let ask = Ask {
		asking: Asking::Question,
		prompt: "Which?".into(),
		choices: Vec::new(),
		free_text: true,
	};
	Signal::Step(Step::of(Act::Ask { key: key.into(), ask }))
}

/// The thread the shell agent holds.
struct Lines(Stage);

/// The id the shell agent's one kind of setting change goes by.
const SET_REQUEST: u64 = 1;

impl Thread for Lines {
	fn withdraw_set(&mut self, _request: u64) -> Option<String> {
		None
	}
	fn open(&mut self, _id: &str, prompt: &str) -> Vec<String> {
		self.0 = Stage::Turn;
		vec![format!("P:{prompt}\n")]
	}
	fn next(&mut self, id: &str, prompt: &str) -> Option<Vec<String>> {
		self.ready().then(|| self.open(id, prompt))
	}
	fn say(&mut self, _id: &str, _text: &str) -> Vec<String> {
		Vec::new()
	}
	fn read(&mut self, line: &str) -> Exchanged {
		let mut out = Exchanged::default();
		match (self.0, line) {
			(Stage::Turn, line) if let Some(answer) = line.strip_prefix("F:") => {
				out.signals.push(Signal::Final(answer.into()));
				self.0 = Stage::Idle;
			}
			(_, line) if let Some(used) = line.strip_prefix("U:").and_then(|used| used.parse().ok()) => {
				let context = Context { used, size: 100 };
				out.signals.push(Signal::Thread(Change::Context(context)));
			}
			(_, "A") => out.signals.push(Signal::SetAnswer {
				request: SET_REQUEST,
				outcome: Ok(()),
			}),
			(Stage::Turn, "Q") => out.signals.push(question("q1")),
			(Stage::Idle, "O") => out.signals.push(question("o1")),
			(Stage::Cancelling, "cancelled") => self.0 = Stage::Idle,
			(Stage::Closing, "closed") => self.0 = Stage::Done,
			_ => {}
		}
		out
	}
	fn skipped(&mut self, skipped: &Skipped) -> Exchanged {
		Exchanged {
			lines: vec![format!("R:skipped {}\n", skipped.member("id").unwrap_or("none"))],
			..Exchanged::default()
		}
	}
	fn settled(&self) -> bool {
		matches!(self.0, Stage::Idle | Stage::Done)
	}
	fn cancel(&mut self) -> Option<Exchanged> {
		let lines = match self.0 {
			Stage::Turn => {
				self.0 = Stage::Cancelling;
				vec!["C\n".into()]
			}
			_ => Vec::new(),
		};
		Some(Exchanged {
			lines,
			..Exchanged::default()
		})
	}
	fn answer(&mut self, _key: &str, answer: Option<rooms_application::live::transcript::Answer>) -> Exchanged {
		let answer = if answer.is_some() { "answered" } else { "declined" };
		Exchanged {
			lines: vec![format!("R:{answer}\n")],
			..Exchanged::default()
		}
	}
	fn close(&mut self) -> Vec<String> {
		self.0 = Stage::Closing;
		vec!["X\n".into()]
	}
	fn ready(&self) -> bool {
		self.0 == Stage::Idle
	}
	fn set(&mut self, set: &Set) -> Option<(u64, String)> {
		match &set.value {
			SetValue::Choice(value) => Some((SET_REQUEST, format!("S:{value}\n"))),
			SetValue::Toggle(_) => None,
		}
	}
}

struct Agent;

impl Harness for Agent {
	fn name(&self) -> &'static str {
		"agent"
	}
	fn program(&self) -> std::ffi::OsString {
		"/bin/sh".into()
	}
	fn invocation(&self, turn: &crate::bot::harness::Turn<'_>) -> Invocation {
		Invocation {
			program: "/bin/sh".into(),
			args: vec!["-c".into(), AGENT.into()],
			env: Vec::new(),
			stdin: Stdin::Thread {
				prompt: turn.prompt.to_owned(),
				thread: Box::new(Lines(Stage::Idle)),
			},
			prepare: Vec::<Prepare>::new(),
			resume: None,
		}
	}
	fn read(&self, _line: &str) -> Vec<Signal> {
		Vec::new()
	}
	fn exit(&self, code: Option<i32>, tail: &str) -> Option<(FailureKind, String)> {
		(code != Some(0)).then(|| (FailureKind::Crash, tail.trim().to_owned()))
	}
}

struct Dirs {
	work: Scratch,
	groups: Scratch,
}

impl Dirs {
	fn new(label: &str) -> Self {
		Self {
			work: Scratch::create(label),
			groups: Scratch::create(&format!("{label}-groups")),
		}
	}
	fn place(&self) -> Place<'_> {
		Place {
			workdir: &self.work,
			groups: &self.groups,
			record: "c1",
		}
	}
	fn recorded(&self) -> bool {
		self.groups.join("c1").exists()
	}
}

fn invocation(dirs: &Dirs, prompt: &str) -> Invocation {
	Agent.invocation(&crate::bot::harness::Turn {
		prompt,
		system: "",
		session: None,
		workdir: &dirs.work,
		home: &dirs.work,
		state: &dirs.work,
		model: None,
		permission: crate::bot::harness::Permission::Full,
		extensions: crate::bot::harness::Extensions::Installed,
	})
}

/// Run the conversation's next turn on a thread that ran its last, as a turn
/// does: give it the prompt, then hear it. An error holds what the bot logs
/// of a thread that could not take it.
async fn resume(live: Live, prompt: String, hearing: Hearing<'_>) -> Result<(Ran, Option<Live>), Vec<String>> {
	match take(live, prompt, hearing.harness, &*hearing.shutdown).await {
		Ok(taken) => Ok(taken.hear(hearing).await),
		Err(Untaken::Stopped(stopped)) => Ok((stopped.0, Some(stopped.1))),
		Err(Untaken::Ended(notes)) => Err(notes),
	}
}

/// Hear a turn with nothing said and `called_off` as its Stop.
async fn hear<T>(
	called_off: Option<watch::Receiver<bool>>,
	deadline: Duration,
	turn: impl AsyncFnOnce(Hearing<'_>) -> T,
) -> T {
	let (_keep, mut shutdown) = watch::channel(false);
	let mut sink = |_| {};
	turn(Hearing {
		harness: &Agent,
		told: Told::new(mpsc::channel(1).1, called_off),
		deadline,
		shutdown: &mut shutdown,
		sink: &mut sink,
	})
	.await
}

fn answer(ran: &Ran) -> &str {
	match &ran.finish {
		Finish::Answered(answer) => answer,
		finish => panic!("no answer: {finish:?}"),
	}
}

const LONG: Duration = Duration::from_secs(20);

async fn first(dirs: &Dirs, prompt: &str) -> (Ran, Option<Live>) {
	first_waiting(dirs, prompt, THREAD_IDLE).await
}

/// The first turn of a thread that waits at most `idle` for its next.
async fn first_waiting(dirs: &Dirs, prompt: &str, idle: Duration) -> (Ran, Option<Live>) {
	let invocation = invocation(dirs, prompt);
	let place = dirs.place();
	let (_keep, mut shutdown) = watch::channel(false);
	let opened = open(invocation, idle, &place, &mut shutdown).unwrap().ok().unwrap();
	hear(None, LONG, async |hearing| opened.first(hearing).await).await
}

#[tokio::test]
async fn the_next_turn_runs_on_the_same_process() {
	let dirs = Dirs::new("bot-thread-next");
	let (ran, live) = first(&dirs, "one").await;
	let (pid, said) = answer(&ran).split_once(' ').unwrap();
	assert_eq!(said, "one");
	let live = live.expect("the thread waits for its next turn");
	assert!(dirs.recorded(), "the waiting process keeps its group record");
	let (ran, live) = hear(None, LONG, async |hearing| resume(live, "two".into(), hearing).await)
		.await
		.expect("the thread takes the turn");
	assert_eq!(answer(&ran), format!("{pid} two"));
	assert_eq!(ran.heard, Heard::Engaged, "a reused session is never retried fresh");
	live.unwrap().close().await;
	assert!(!dirs.recorded(), "a closed process leaves no group record");
}

#[tokio::test]
async fn what_the_thread_reports_between_turns_is_kept_until_its_process_ends() {
	let dirs = Dirs::new("bot-thread-reported");
	let (_, live) = first(&dirs, "one").await;
	let live = live.unwrap();
	let mut watch = live.watch();
	let set = Set {
		id: "used".into(),
		value: SetValue::Choice("7".into()),
	};
	let toggle = || Set {
		id: "used".into(),
		value: SetValue::Toggle(true),
	};
	assert_eq!(timeout(LONG, watch.set(set)).await.unwrap(), Ok(()));
	let context = Some(Context { used: 7, size: 100 });
	assert_eq!(
		watch.reported.borrow_and_update().context,
		context,
		"the change shows before its answer"
	);
	assert_eq!(watch.set(toggle()).await, Err(Unset::NotNow));
	live.close().await;
	assert!(
		watch.reported.changed().await.is_err(),
		"the report ends with its process"
	);
	assert_eq!(watch.set(toggle()).await, Err(Unset::Ended));
}

#[tokio::test]
async fn stop_cancels_the_turn_and_keeps_the_process() {
	let dirs = Dirs::new("bot-thread-stop");
	let (_, live) = first(&dirs, "one").await;
	let (call_off, called_off) = watch::channel(false);
	call_off.send_replace(true);
	let (ran, live) = hear(Some(called_off), LONG, async |hearing| {
		resume(live.unwrap(), "wait".into(), hearing).await
	})
	.await
	.unwrap();
	assert_eq!(ran.finish, Finish::CalledOff);
	let live = live.expect("the stopped thread takes the next turn");
	let (ran, _) = hear(None, LONG, async |hearing| resume(live, "three".into(), hearing).await)
		.await
		.unwrap();
	assert!(answer(&ran).ends_with(" three"));
}

/// A stop raised once the thread took the turn and before it is heard, as
/// while the turn is shown, cancels it when it is heard.
#[tokio::test]
async fn a_stop_raised_before_a_taken_turn_is_heard_cancels_it() {
	let dirs = Dirs::new("bot-thread-stop-taken");
	let (_, live) = first(&dirs, "one").await;
	let (call_off, called_off) = watch::channel(false);
	let (ran, live) = hear(Some(called_off), LONG, async |hearing| {
		let Ok(taken) = take(live.unwrap(), "wait".into(), hearing.harness, &*hearing.shutdown).await else {
			panic!("the waiting thread did not take the turn");
		};
		call_off.send_replace(true);
		taken.hear(hearing).await
	})
	.await;
	assert_eq!(ran.finish, Finish::CalledOff);
	let live = live.expect("the stopped thread takes the next turn");
	let (ran, _) = hear(None, LONG, async |hearing| resume(live, "three".into(), hearing).await)
		.await
		.unwrap();
	assert!(answer(&ran).ends_with(" three"));
}

#[tokio::test]
async fn a_process_that_exits_mid_turn_fails_it_and_is_not_kept() {
	let dirs = Dirs::new("bot-thread-exit");
	let (_, live) = first(&dirs, "one").await;
	let (ran, live) = hear(None, LONG, async |hearing| {
		resume(live.unwrap(), "die".into(), hearing).await
	})
	.await
	.unwrap();
	assert_eq!(ran.finish, Finish::Failed(FailureKind::Crash, "boom".into()));
	assert!(live.is_none());
	assert!(!dirs.recorded());
}

#[tokio::test]
async fn a_thread_idle_past_its_bound_closes_and_takes_no_next_turn() {
	let dirs = Dirs::new("bot-thread-idle");
	let idle = Duration::from_millis(200);
	let (_, live) = first_waiting(&dirs, "one", idle).await;
	let live = live.expect("the thread waits for its next turn");
	let started = Instant::now();
	while dirs.recorded() {
		assert!(started.elapsed() < idle + EXIT_GRACE, "the idle thread did not close");
		tokio::time::sleep(Duration::from_millis(20)).await;
	}
	let next = hear(None, LONG, async |hearing| resume(live, "two".into(), hearing).await).await;
	assert!(next.is_err(), "a closed thread took the next turn");
}

/// A waiting process that ends before it takes the next turn is reported as
/// a turn's exit is, and the turn starts a new process.
#[tokio::test]
async fn a_waiting_process_that_ends_before_the_next_turn_reports_its_exit() {
	let dirs = Dirs::new("bot-thread-ended-waiting");
	let (ran, live) = first(&dirs, "one").await;
	let (pid, _) = answer(&ran).split_once(' ').unwrap();
	let live = live.expect("the thread waits for its next turn");
	let killed = std::process::Command::new("kill")
		.args(["-KILL", pid])
		.status()
		.unwrap();
	assert!(killed.success());
	let started = Instant::now();
	while dirs.recorded() {
		assert!(started.elapsed() < LONG, "the killed process was not reaped");
		tokio::time::sleep(Duration::from_millis(20)).await;
	}
	let next = hear(None, LONG, async |hearing| resume(live, "two".into(), hearing).await).await;
	let notes = next.err().expect("an ended process took the next turn");
	assert!(
		notes[0].starts_with("the waiting agent ended before it took the turn"),
		"{notes:?}"
	);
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
	let (_replies, replied) = tokio::sync::broadcast::channel(1);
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

#[tokio::test]
async fn the_table_closes_the_thread_whose_turn_ended_longest_ago() {
	let dirs: Vec<Dirs> = (0..=MAX_LIVE_THREADS)
		.map(|n| Dirs::new(&format!("bot-thread-bound-{n}")))
		.collect();
	let mut threads = Threads::default();
	for (n, dirs) in dirs.iter().enumerate() {
		let (_, live) = first(dirs, "one").await;
		threads.put(
			format!("s{n}"),
			ConversationId::new(format!("c{n}")),
			String::new(),
			live.unwrap(),
			None,
		);
	}
	let started = Instant::now();
	while dirs[0].recorded() {
		assert!(started.elapsed() < EXIT_GRACE, "the oldest thread did not close");
		tokio::time::sleep(Duration::from_millis(20)).await;
	}
	assert!(threads.take("s0").is_none());
	assert!(dirs[1..].iter().all(Dirs::recorded));
	assert_eq!(
		threads.conversations().count(),
		MAX_LIVE_THREADS,
		"a closed thread keeps its directory"
	);
	for task in threads.close_all() {
		task.await.unwrap();
	}
	assert!(dirs.iter().all(|dirs| !dirs.recorded()));
}

/// A thread let go of past the bound holds its stem until it has closed, so
/// a turn for its conversation waits instead of starting a second process.
#[tokio::test]
async fn an_evicted_thread_holds_its_stem_until_it_closes() {
	let dirs: Vec<Dirs> = (0..=MAX_LIVE_THREADS)
		.map(|n| Dirs::new(&format!("bot-thread-evicted-{n}")))
		.collect();
	let threads = std::cell::RefCell::new(Threads::default());
	for (n, dirs) in dirs.iter().enumerate() {
		let (_, live) = first(dirs, "one").await;
		let conversation = ConversationId::new(format!("c{n}"));
		threads
			.borrow_mut()
			.put(format!("s{n}"), conversation, String::new(), live.unwrap(), None);
	}
	let Holder::Closing(mut ended) = threads.borrow().holder("s0") else {
		panic!("the evicted thread holds its stem while it closes");
	};
	let closed = async { while ended.changed().await.is_ok() {} };
	tokio::time::timeout(Duration::from_secs(5), closed)
		.await
		.expect("the evicted thread closes");
	assert!(matches!(threads.borrow().holder("s0"), Holder::Vacant));
	assert!(matches!(threads.borrow().holder("s1"), Holder::Parked));
	let tasks = threads.borrow_mut().close_all();
	for task in tasks {
		task.await.unwrap();
	}
}

/// Wait until the task holding `live` has told at least `count` events.
async fn told(live: &Live, count: usize) {
	let started = Instant::now();
	while live.events.len() < count {
		assert!(started.elapsed() < LONG, "the thread told too little");
		tokio::time::sleep(Duration::from_millis(10)).await;
	}
}

#[tokio::test]
async fn a_reopened_threads_next_turn_hears_only_its_own_answer() {
	let dirs = Dirs::new("bot-thread-reopened");
	let place = dirs.place();
	let (_keep, mut shutdown) = watch::channel(false);
	let opened = open(invocation(&dirs, "one"), THREAD_IDLE, &place, &mut shutdown)
		.unwrap()
		.ok()
		.unwrap();
	let live = opened.into_live();
	told(&live, 2).await;
	let (ran, live) = hear(None, LONG, async |hearing| resume(live, "two".into(), hearing).await)
		.await
		.expect("the thread takes the turn");
	let answer = answer(&ran);
	assert!(answer.ends_with(" two") && !answer.contains(" one"), "{answer}");
	live.unwrap().close().await;
}

#[tokio::test]
async fn a_line_said_as_the_turn_settles_starts_the_turn_that_answers_it() {
	let dirs = Dirs::new("bot-thread-said-late");
	let place = dirs.place();
	let (_keep, mut shutdown) = watch::channel(false);
	let opened = open(invocation(&dirs, "one"), THREAD_IDLE, &place, &mut shutdown)
		.unwrap()
		.ok()
		.unwrap();
	told(&opened.live, 2).await;
	let (say, said) = mpsc::channel(1);
	say.try_send("two".into()).unwrap();
	let mut sink = |_| {};
	let hearing = Hearing {
		harness: &Agent,
		told: Told::new(said, None),
		deadline: LONG,
		shutdown: &mut shutdown,
		sink: &mut sink,
	};
	let (ran, live) = opened.first(hearing).await;
	let answer = answer(&ran);
	assert!(answer.contains(" one") && answer.contains(" two"), "{answer}");
	live.unwrap().close().await;
}

#[tokio::test]
async fn a_line_unanswered_at_the_deadline_is_noted() {
	let dirs = Dirs::new("bot-thread-said-unanswered");
	let place = dirs.place();
	let (_keep, mut shutdown) = watch::channel(false);
	let opened = open(invocation(&dirs, "wait"), THREAD_IDLE, &place, &mut shutdown)
		.unwrap()
		.ok()
		.unwrap();
	let (say, said) = mpsc::channel(1);
	say.try_send("two".into()).unwrap();
	let mut sink = |_| {};
	let hearing = Hearing {
		harness: &Agent,
		told: Told::new(said, None),
		deadline: Duration::from_millis(200),
		shutdown: &mut shutdown,
		sink: &mut sink,
	};
	let (ran, live) = opened.first(hearing).await;
	assert_eq!(ran.finish, Finish::TimedOut);
	assert!(
		ran.notes
			.iter()
			.any(|note| note == "the harness ended before it answered everything said to it"),
		"{:?}",
		ran.notes
	);
	assert!(live.is_none());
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
