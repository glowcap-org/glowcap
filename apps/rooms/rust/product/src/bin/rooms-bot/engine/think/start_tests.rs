//! What a turn's start asks of the session before its agent has the prompt:
//! every session call by name, in order, with the fsyncs between them,
//! against the stand-in session and a shell agent that holds a thread.
use super::*;
use crate::bot::{
	classify::{Seq, Trigger},
	config::Config,
	conversations::Conversations,
	engine::{Publishing, env::Core},
	harness::{Exchanged, Extensions, Harness, Invocation, Permission, Signal, Skipped, Stdin, Thread},
	harness_sessions::HarnessSessions,
	ledger::{Asked, Ledger},
	rooms::{
		ActionSettled, Attachment, Base, Batch, Called, ConversationId, Cursor, Echo, Handback, Handle, Holder, Hosted,
		Kind, LineLink, OpenSettled, Opening, Outcome, Outgoing, RoomWatch, RoomsError, Scope, Share, ShareName,
		Shared, Wait, files::Files,
	},
	status::{Access, Facts},
	store::Store,
};
use rooms_application::{
	live::{Detail, Held, Live},
	room::{author::Author, line_ref::LineRef, threads::PublicationKey},
};
use rooms_services::session::attached::Introduction;
use rooms_testing::scratch::Scratch;
use std::{
	collections::BTreeSet,
	path::Path,
	sync::{Arc, Mutex},
};

/// What the start asked, in order: each session call, the fsyncs made since
/// the entry before it, and the moment the agent was given its prompt.
#[derive(Clone, Default)]
struct Calls(Arc<Mutex<(Vec<String>, u64)>>);

impl Calls {
	/// Note a session call, and let every other call the start makes run
	/// before it answers, as a session's round trip would.
	async fn call(&self, what: &str) {
		self.note(what);
		tokio::task::yield_now().await;
	}

	fn note(&self, what: &str) {
		let mut calls = self.0.lock().unwrap();
		let synced = rooms_platform::storage::synced();
		let since = synced - calls.1;
		calls.1 = synced;
		if since > 0 {
			calls.0.push(format!("{since} fsync"));
		}
		calls.0.push(what.to_owned());
	}

	/// Everything noted since the last take.
	fn take(&self) -> Vec<String> {
		let mut calls = self.0.lock().unwrap();
		calls.1 = rooms_platform::storage::synced();
		std::mem::take(&mut calls.0)
	}
}

/// What `calls` noted up to the agent's prompt, and nothing after.
fn until_agent(mut calls: Vec<String>) -> Vec<String> {
	if let Some(at) = calls.iter().position(|what| what == AGENT) {
		calls.truncate(at + 1);
	}
	calls
}

/// The entry that marks the agent given its prompt.
const AGENT: &str = "agent has the prompt";

/// The stand-in session, noting each call made of it.
struct Counting {
	files: Files,
	calls: Calls,
}

impl Rooms for Counting {
	fn requires_direct_scope(&self) -> bool {
		self.files.requires_direct_scope()
	}
	async fn opening(&self, scope: &Scope, events: &[Cursor]) -> Result<Opening, RoomsError> {
		self.calls.call("opening").await;
		self.files.opening(scope, events).await
	}
	async fn scoped_base(&self, scope: &Scope) -> Result<Option<Base>, RoomsError> {
		self.calls.call("scoped_base").await;
		self.files.scoped_base(scope).await
	}
	async fn publish_direct_thread(
		&self,
		handle: Handle,
		scope: &Scope,
		link: &LineLink,
		present: bool,
	) -> Result<(), RoomsError> {
		self.calls.call("publish_direct_thread").await;
		self.files.publish_direct_thread(handle, scope, link, present).await
	}
	async fn events(&self, after: &Cursor, wait: Wait) -> Result<Batch, RoomsError> {
		self.calls.call("events").await;
		self.files.events(after, wait).await
	}
	async fn base(&self) -> Result<Base, RoomsError> {
		self.calls.call("base").await;
		self.files.base().await
	}
	async fn send(&self, line: &Outgoing<'_>, base: Base) -> Result<Outcome, RoomsError> {
		self.calls.call("send").await;
		self.files.send(line, base).await
	}
	async fn observe(&self, line: &Outgoing<'_>, base: Base) -> Result<Outcome, RoomsError> {
		self.calls.call("observe").await;
		self.files.observe(line, base).await
	}
	async fn keep(&self, line: &Outgoing<'_>, base: Base) -> Result<Option<u64>, RoomsError> {
		self.calls.call("keep").await;
		self.files.keep(line, base).await
	}
	async fn release(&self, line: &Outgoing<'_>, base: Base) -> Result<Handback, RoomsError> {
		self.calls.call("release").await;
		self.files.release(line, base).await
	}
	async fn holder(&self, operation: &str) -> Result<Holder, RoomsError> {
		self.calls.call("holder").await;
		self.files.holder(operation).await
	}
	async fn held(&self) -> Result<Vec<String>, RoomsError> {
		self.calls.call("held").await;
		self.files.held().await
	}
	async fn own_nick(&self, conversation: &ConversationId) -> Result<Option<String>, RoomsError> {
		self.calls.call("own_nick").await;
		self.files.own_nick(conversation).await
	}
	async fn undeclared_room(&self) -> Result<Option<(ConversationId, Base)>, RoomsError> {
		self.calls.call("undeclared_room").await;
		self.files.undeclared_room().await
	}
	async fn room_needs_kind(&self) {
		self.files.room_needs_kind().await;
	}
	async fn declare_bot(&self, operation: &str, room: &ConversationId, base: Base) -> Result<(), RoomsError> {
		self.calls.call("declare_bot").await;
		self.files.declare_bot(operation, room, base).await
	}
	async fn echoed(&self, line: &Outgoing<'_>, after: &Cursor) -> Result<Echo, RoomsError> {
		self.calls.call("echoed").await;
		self.files.echoed(line, after).await
	}
	async fn fetch(
		&self,
		attachment: &Attachment,
		destination: &Path,
		stop: impl Future<Output = ()>,
	) -> Result<u64, RoomsError> {
		self.calls.call("fetch").await;
		self.files.fetch(attachment, destination, stop).await
	}
	async fn settle_open(
		&self,
		operation: &str,
		base: Base,
		introduction: &Introduction,
	) -> Result<OpenSettled, RoomsError> {
		self.calls.call("settle_open").await;
		self.files.settle_open(operation, base, introduction).await
	}
	async fn release_open(
		&self,
		operation: &str,
		base: Base,
		introduction: &Introduction,
	) -> Result<Handback, RoomsError> {
		self.calls.call("release_open").await;
		self.files.release_open(operation, base, introduction).await
	}
	async fn settle_action(&self, operation: &str) -> Result<ActionSettled, RoomsError> {
		self.calls.call("settle_action").await;
		self.files.settle_action(operation).await
	}
	async fn release_action(&self, operation: &str) -> Result<Handback, RoomsError> {
		self.calls.call("release_action").await;
		self.files.release_action(operation).await
	}
	async fn host<K: Live>(&self, state: &K, share: &Share) -> Result<Hosted, RoomsError> {
		self.calls.call(&format!("host {}", K::KIND)).await;
		self.files.host(state, share).await
	}
	async fn open<K: Live>(&self, state: &K, under: Option<(Handle, Held)>) -> Result<Handle, RoomsError> {
		self.calls.call(&format!("open {}", K::KIND)).await;
		self.files.open(state, under).await
	}
	async fn link(&self, parent: Handle, number: Held, target: Handle) -> Result<(), RoomsError> {
		self.calls.call("link").await;
		self.files.link(parent, number, target).await
	}
	async fn share<K: Live>(
		&self,
		handle: Handle,
		share: &Share,
		named: Option<&ShareName>,
	) -> Result<Shared, RoomsError> {
		self.calls.call(&format!("share {}", K::KIND)).await;
		self.files.share::<K>(handle, share, named).await
	}
	async fn publication_seats_changed(&self) -> Vec<ConversationId> {
		self.files.publication_seats_changed().await
	}
	async fn publish_thread(
		&self,
		host: Handle,
		conversation: &ConversationId,
		key: &PublicationKey,
		watch: &mut RoomWatch,
	) -> Result<(), RoomsError> {
		self.calls.call("publish_thread").await;
		self.files.publish_thread(host, conversation, key, watch).await
	}
	async fn withdraw(&self, handle: Handle) -> Result<(), RoomsError> {
		self.calls.call("withdraw").await;
		self.files.withdraw(handle).await
	}
	async fn change<K: Live>(&self, handle: Handle, change: &K::Change) -> Result<(), RoomsError> {
		self.calls.call(&format!("change {}", K::KIND)).await;
		self.files.change::<K>(handle, change).await
	}
	async fn called(&self) -> Called {
		self.files.called().await
	}
	async fn settle(&self, called: &Called, outcome: Result<(), &str>) -> Result<(), RoomsError> {
		self.calls.call("settle").await;
		self.files.settle(called, outcome).await
	}
}

/// A shell agent that answers each `P` line with `F` and each `X` with
/// `closed`, so its thread takes the conversation's next turn.
const SHELL: &str = r#"while read -r line; do
case "$line" in
P) echo F ;;
X) echo closed ;;
esac
done"#;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Stage {
	Idle,
	Turn,
	Closing,
	Done,
}

/// The shell agent's thread, which notes when the agent is given a prompt,
/// and takes a next turn only when `takes_next`.
struct Script {
	stage: Stage,
	calls: Calls,
	takes_next: bool,
}

impl Thread for Script {
	fn open(&mut self, _id: &str, _prompt: &str) -> Vec<String> {
		self.calls.note(AGENT);
		self.stage = Stage::Turn;
		vec!["P\n".into()]
	}
	fn next(&mut self, id: &str, prompt: &str) -> Option<Vec<String>> {
		(self.takes_next && self.ready()).then(|| self.open(id, prompt))
	}
	fn say(&mut self, _id: &str, _text: &str) -> Vec<String> {
		Vec::new()
	}
	fn read(&mut self, line: &str) -> Exchanged {
		let mut out = Exchanged::default();
		match (self.stage, line) {
			(Stage::Turn, "F") => {
				out.signals.push(Signal::Final("done".into()));
				self.stage = Stage::Idle;
			}
			(Stage::Closing, "closed") => self.stage = Stage::Done,
			_ => {}
		}
		out
	}
	fn skipped(&mut self, _skipped: &Skipped) -> Exchanged {
		Exchanged::default()
	}
	fn settled(&self) -> bool {
		matches!(self.stage, Stage::Idle | Stage::Done)
	}
	fn cancel(&mut self) -> Option<Exchanged> {
		None
	}
	fn answer(&mut self, _key: &str, _answer: Option<rooms_application::live::transcript::Answer>) -> Exchanged {
		Exchanged::default()
	}
	fn close(&mut self) -> Vec<String> {
		self.stage = Stage::Closing;
		vec!["X\n".into()]
	}
	fn ready(&self) -> bool {
		self.stage == Stage::Idle
	}
	fn set(&mut self, _set: &rooms_application::agents::thread::Set) -> Option<(u64, String)> {
		None
	}
	fn withdraw_set(&mut self, _request: u64) -> Option<String> {
		None
	}
}

struct Agent {
	calls: Calls,
	takes_next: bool,
}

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
			args: vec!["-c".into(), SHELL.into()],
			env: Vec::new(),
			stdin: Stdin::Thread {
				prompt: turn.prompt.to_owned(),
				thread: Box::new(Script {
					stage: Stage::Idle,
					calls: self.calls.clone(),
					takes_next: self.takes_next,
				}),
			},
			prepare: Vec::new(),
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

/// A line `ann` said in the room's main stream, as event `seq`.
fn asked(seq: u64) -> Asked {
	let said = LineRef::new(seq, "ann", seq)
		.unwrap()
		.with_author(Author::parse("11111111111111111111111111111111"));
	Asked {
		conversation: ConversationId::new("room"),
		kind: Kind::Room,
		triggers: vec![Trigger {
			thread: Default::default(),
			opening_until: None,
			scope: None,
			seq: Seq(seq),
			event: Cursor::new(format!("e{seq}")).unwrap(),
			line: format!("l{seq}"),
			said: Some(said),
			from: Some("ann".into()),
			text: "hello".into(),
			files: Vec::new(),
		}],
	}
}

/// Two turns of one room, whose first starts the agent's process and whose
/// second the waiting agent takes when it `takes_next`. Answers what each
/// turn asked of the session.
async fn two_turns(label: &str, takes_next: bool) -> (Vec<String>, Vec<String>) {
	let scratch = Scratch::create(label);
	let (bot, session) = (scratch.join("bot"), scratch.join("session"));
	std::fs::create_dir_all(&session).unwrap();
	std::fs::write(session.join("hosting"), "").unwrap();
	let store = Store::open(&bot).unwrap();
	crate::bot::identity::seed(&store).unwrap();
	let calls = Calls::default();
	let rooms = Counting {
		files: Files::open(&session),
		calls: calls.clone(),
	};
	let harness = Agent {
		calls: calls.clone(),
		takes_next,
	};
	let config = Config {
		harness: "agent".into(),
		model: None,
		permission: Permission::Safe,
		extensions: Extensions::None,
		watch_detail: Detail::Outline,
		deadline_secs: 30,
		glowcap: "/bin/true".into(),
		conversation_limit: 100,
		instructions: None,
		workdir: None,
		session_scope: Default::default(),
	};
	let facts = Facts {
		access: Access::Active,
		..Facts::default()
	};
	let ledger = Ledger::start(&store, Cursor::start()).unwrap();
	let core = Core::new(&rooms, &store, ledger, facts, BTreeSet::new(), Publishing::Nowhere);
	let env = Env::new(
		core,
		&config,
		&harness,
		HarnessSessions::load(&store).unwrap(),
		Conversations::load(&store).unwrap(),
	);
	let (_halt, mut stop) = watch::channel(false);
	let start = |seq| {
		let id = env.ledger.borrow_mut().begin(&store, asked(seq)).unwrap();
		calls.take();
		id
	};
	let first = start(1);
	assert_eq!(run(&env, first, &mut stop).await.unwrap(), Step::Deliver);
	let fresh = calls.take();
	let second = start(2);
	assert_eq!(run(&env, second, &mut stop).await.unwrap(), Step::Deliver);
	(fresh, calls.take())
}

/// Each list is what a start asked of the session before the agent had the
/// prompt: one that starts the agent's process, and one the waiting agent
/// takes.
#[tokio::test]
async fn a_turn_start_asks_the_session_only_what_the_agent_needs_first() {
	let (fresh, waiting) = two_turns("bot-turn-start-calls", true).await;
	let (fresh, waiting) = (until_agent(fresh), until_agent(waiting));
	// The operator's reference lists the turn (open, share, link, change bot)
	// while the agent line posts (base, send, keep).
	let first = [
		"2 fsync",
		"host transcript",
		"6 fsync",
		"open bot",
		"base",
		"2 fsync",
		"send",
		"share bot",
		"2 fsync",
		"link",
		"2 fsync",
		"keep",
		"2 fsync",
		"change bot",
		"6 fsync",
		AGENT,
	];
	// The waiting agent takes the prompt before the turn is shown in its
	// thread, as a new agent does.
	let next = [
		"2 fsync",
		"host transcript",
		"2 fsync",
		"link",
		"base",
		"2 fsync",
		"send",
		"change bot",
		"2 fsync",
		"keep",
		"6 fsync",
		AGENT,
	];
	assert_eq!(
		(fresh, waiting),
		(first.map(String::from).to_vec(), next.map(String::from).to_vec())
	);
}

/// A waiting agent that cannot take the turn gives it to a new agent, and the
/// turn is linked once, with the new agent's thread.
#[tokio::test]
async fn a_turn_the_waiting_agent_cannot_take_starts_a_new_agent_linked_once() {
	let (_, second) = two_turns("bot-turn-start-untaken", false).await;
	let count = |call: &str| second.iter().filter(|what| *what == call).count();
	assert_eq!(count(AGENT), 1, "one new agent has the prompt: {second:?}");
	// The operator's reference links the transcript, and the transcript's
	// head and the agent's thread link each other once.
	assert_eq!(count("link"), 3, "{second:?}");
	assert_eq!(count("change thread"), 1, "the thread lists the turn once: {second:?}");
}
