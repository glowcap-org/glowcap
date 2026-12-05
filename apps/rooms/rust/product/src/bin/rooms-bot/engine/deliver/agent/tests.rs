//! The agent line and the rewrite of it, against the stand-in session and
//! through the same step machine every reply line goes through. A crash is a
//! child process the fault points kill with SIGKILL, and the proof resumes
//! from the files it left.
#![cfg(feature = "test-support")]
use super::*;
use crate::bot::engine::deliver::refusal::REWRITE_REFUSED;
use crate::bot::rooms::Spot;
use crate::bot::words::AGENT_LINE_LEFT;
use crate::bot::{
	classify::{Seq, Trigger},
	engine::{Publishing, env::Core},
	ledger::{AgentLine, Asked, Attempt, Content, Ledger, Part, Phase},
	rooms::{Base, ConversationId, Cursor, Kind, Outgoing, Rooms, files::Files, transcript_links},
	status::{Access, Facts},
	store::Store,
};
use rooms_testing::scratch::Scratch;
use std::{
	cell::RefCell, collections::BTreeSet, os::unix::process::ExitStatusExt, path::PathBuf, process::Command, rc::Rc,
};

const ANSWER: &str = "the answer";
const ROOT: &str = "GLOWCAP_ROOMS_BOT_AGENT_ROOT";
const CASE: &str = "GLOWCAP_ROOMS_BOT_AGENT_CASE";
const POINTS: [&str; 4] = ["before-send", "after-send", "after-commit", "after-record"];
const ID: TurnId = TurnId(0);

struct Rig {
	_scratch: Option<Scratch>,
	root: PathBuf,
	/// The store, which one process holds at a time. A crash test closes it
	/// while its child runs.
	held: RefCell<Option<Rc<Store>>>,
}

impl Rig {
	fn new(label: &str) -> Self {
		let scratch = Scratch::create(label);
		let root = scratch.to_path_buf();
		std::fs::create_dir_all(root.join("session")).unwrap();
		let rig = Self {
			_scratch: Some(scratch),
			root,
			held: RefCell::new(None),
		};
		crate::bot::identity::seed(&rig.store()).unwrap();
		rig
	}

	fn store(&self) -> Rc<Store> {
		let mut held = self.held.borrow_mut();
		let store = held.get_or_insert_with(|| Rc::new(Store::open(&self.root.join("bot")).unwrap()));
		Rc::clone(store)
	}

	fn close(&self) {
		self.held.borrow_mut().take();
	}

	fn rooms(&self) -> Files {
		Files::open(&self.root.join("session"))
	}

	fn faults(&self, faults: &str) {
		std::fs::write(self.root.join("session/send-faults"), faults).unwrap();
	}

	fn log(&self) -> String {
		std::fs::read_to_string(self.root.join("bot/bot.log")).unwrap_or_default()
	}

	fn ledger(&self) -> Ledger {
		Ledger::load(&self.store()).unwrap().unwrap()
	}

	/// Every call the session answered, as `(call, operation, base)`.
	fn calls(&self) -> Vec<(String, String, u64)> {
		let text = std::fs::read_to_string(self.root.join("session/calls.jsonl")).unwrap_or_default();
		text.lines()
			.map(|line| serde_json::from_str::<serde_json::Value>(line).unwrap())
			.map(|row| {
				(
					row["call"].as_str().unwrap().to_owned(),
					row["operation"].as_str().unwrap().to_owned(),
					row["base"].as_u64().unwrap(),
				)
			})
			.collect()
	}
}

fn core<'a>(rooms: &'a Files, store: &'a Store, ledger: Ledger, by_echo: BTreeSet<String>) -> Core<'a, Files> {
	let facts = Facts {
		access: Access::Active,
		..Facts::default()
	};
	Core::new(rooms, store, ledger, facts, by_echo, Publishing::Nowhere)
}

fn stop() -> watch::Receiver<bool> {
	watch::channel(false).1
}

/// A ledger with one running turn that began its agent line.
fn begun(rig: &Rig) {
	let store = rig.store();
	let mut ledger = Ledger::start(&store, Cursor::start()).unwrap();
	let trigger = Trigger {
		thread: Default::default(),
		opening_until: None,
		scope: None,
		seq: Seq(1),
		event: Cursor::new("e1".to_owned()).unwrap(),
		line: "l1".into(),
		said: None,
		from: None,
		text: "asked".into(),
		files: Vec::new(),
	};
	let asked = Asked {
		conversation: ConversationId::new("c1"),
		kind: Kind::Direct,
		triggers: vec![trigger],
	};
	let id = ledger.begin(&store, asked).unwrap();
	assert_eq!(id, ID);
	ledger
		.begin_agent_line(&store, id, "agent-op".into(), transcript_links(), Spot::default())
		.unwrap();
}

fn reply(rig: &Rig, operation: &str) {
	let store = rig.store();
	let mut ledger = rig.ledger();
	let part = Part {
		operation: operation.into(),
		text: ANSWER.into(),
	};
	ledger.answer(&store, ID, Content::Answer, vec![part]).unwrap();
}

async fn settle(rig: &Rig) -> Settling {
	let (rooms, store) = (rig.rooms(), rig.store());
	let env = core(&rooms, &store, rig.ledger(), BTreeSet::new());
	settle_agent_line(&env, ID, &mut stop(), Some(Duration::from_secs(20)))
		.await
		.unwrap()
}

async fn deliver(rig: &Rig) {
	let (rooms, store) = (rig.rooms(), rig.store());
	let env = core(&rooms, &store, rig.ledger(), BTreeSet::new());
	let step = drive(&env, ID, &mut stop(), Mode::Deliver).await.unwrap();
	assert_eq!(step, Step::Finished);
}

/// A turn whose agent line posted as line 1 and whose reply is fixed.
async fn posted(rig: &Rig, operation: &str) {
	begun(rig);
	assert_eq!(settle(rig).await, Settling::Settled);
	assert_eq!(
		rig.ledger().agent_line(ID),
		Some(&AgentLine::Posted {
			line: 1,
			replies: Spot::default()
		})
	);
	reply(rig, operation);
}

/// Run the child that the fault `point` kills, in the state `rig` holds.
fn killed_at(rig: &Rig, case: &str, point: &str) {
	rig.close();
	let name = format!("{}::child", module_path!().split_once("::").unwrap().1);
	let status = Command::new(std::env::current_exe().unwrap())
		.args(["--exact", &name, "--nocapture", "--test-threads=1"])
		.env(ROOT, &rig.root)
		.env(CASE, case)
		.env("GLOWCAP_ROOMS_BOT_FAULT", point)
		.status()
		.unwrap();
	assert_eq!(status.signal(), Some(9), "the child never reached {point} ({status})");
}

/// The process a crash test kills. Run on its own it does nothing.
#[tokio::test]
async fn child() {
	let (Some(root), Some(case)) = (std::env::var_os(ROOT), std::env::var_os(CASE)) else {
		return;
	};
	let rig = Rig {
		_scratch: None,
		root: root.into(),
		held: RefCell::new(None),
	};
	if case == "agent" {
		settle(&rig).await;
	} else {
		deliver(&rig).await;
	}
}

fn only_the_agent_line(rig: &Rig) {
	let book = rig.rooms().book().unwrap();
	assert_eq!(book.len(), 1, "{book:?}");
	assert_eq!((book[0].number, book[0].links.clone()), (1, transcript_links()));
	assert_eq!(rig.rooms().posted().unwrap(), ["agent-op"]);
	assert_eq!(
		rig.ledger().agent_line(ID),
		Some(&AgentLine::Posted {
			line: 1,
			replies: Spot::default()
		})
	);
}

fn only_the_rewrite(rig: &Rig) {
	let book = rig.rooms().book().unwrap();
	assert_eq!(book.len(), 1, "{book:?}");
	assert_eq!(
		(book[0].text.as_str(), book[0].links.clone()),
		(ANSWER, transcript_links()),
		"the rewrite changed the line's links or missed its text"
	);
	assert_eq!(rig.rooms().posted().unwrap(), ["agent-op"], "a rewrite posted a line");
	assert!(matches!(rig.ledger().phase(ID), Some(Phase::Done { .. })));
}

/// The sends of every operation but the agent line's, in order.
fn reply_sends(rig: &Rig) -> Vec<String> {
	let sends = rig
		.calls()
		.into_iter()
		.filter(|(call, op, _)| call == "send" && op != "agent-op");
	sends.map(|(_, op, _)| op).collect()
}

/// Record the reply's rewrite as sent at the session's base, with no send.
async fn recorded_as_sent(rig: &Rig) -> Base {
	let base = rig.rooms().base().await.unwrap();
	let sent = Attempt::Sent {
		base,
		after: Cursor::start(),
		looks: 0,
	};
	rig.ledger().attempt(&rig.store(), ID, sent).unwrap();
	base
}

#[tokio::test]
async fn an_agent_line_killed_at_each_point_resumes_to_one_posted_line() {
	for point in POINTS {
		let rig = Rig::new(&format!("bot-agent-kill-{point}"));
		begun(&rig);
		killed_at(&rig, "agent", &format!("agent-line:{point}"));
		assert_eq!(settle(&rig).await, Settling::Settled, "{point}");
		only_the_agent_line(&rig);
	}
}

#[tokio::test]
async fn a_rewrite_killed_at_each_point_resumes_to_one_applied_rewrite() {
	for point in POINTS {
		let rig = Rig::new(&format!("bot-rewrite-kill-{point}"));
		posted(&rig, "reply-op").await;
		killed_at(&rig, "reply", point);
		deliver(&rig).await;
		only_the_rewrite(&rig);
	}
}

#[tokio::test]
async fn a_rewrite_whose_receipt_is_gone_from_a_line_still_empty_is_sent_again_at_its_base() {
	let rig = Rig::new("bot-rewrite-gone");
	posted(&rig, "reply-op").await;
	let base = recorded_as_sent(&rig).await;
	deliver(&rig).await;
	only_the_rewrite(&rig);
	assert_eq!(rig.rooms().echo_reads().unwrap(), ["reply-op"]);
	let sends: Vec<_> = rig
		.calls()
		.into_iter()
		.filter(|(call, op, _)| call == "send" && op == "reply-op")
		.collect();
	assert_eq!(sends, [("send".to_owned(), "reply-op".to_owned(), base.0)]);
}

/// The receipt cannot say whether the rewrite applied, and the line holds
/// the answer, so the rewrite is settled and never sent again.
#[tokio::test]
async fn a_rewrite_with_an_unknown_receipt_is_settled_by_its_line_holding_the_answer() {
	let rig = Rig::new("bot-rewrite-unknown");
	posted(&rig, "reply-op").await;
	rig.faults("unknown\n");
	deliver(&rig).await;
	only_the_rewrite(&rig);
	assert_eq!(reply_sends(&rig), ["reply-op"]);
	assert_eq!(rig.rooms().echo_reads().unwrap(), ["reply-op"]);
}

/// Nothing says the rewrite applied, so it is given up on as any line is:
/// its receipt is released, it is never sent again, and the line stays as it
/// was posted.
#[tokio::test]
async fn a_rewrite_nobody_can_confirm_is_given_up_on_and_never_sent_again() {
	let rig = Rig::new("bot-rewrite-vanished");
	posted(&rig, "reply-op").await;
	rig.faults("vanished\n");
	deliver(&rig).await;
	assert_eq!(reply_sends(&rig), ["reply-op"]);
	let book = rig.rooms().book().unwrap();
	assert_eq!((book.len(), book[0].text.as_str()), (1, ""), "{book:?}");
	assert!(rig.log().contains(crate::bot::words::MOVED_ON), "{}", rig.log());
	assert!(
		rig.rooms().held().await.unwrap().is_empty(),
		"the receipt was left held"
	);
	assert!(matches!(rig.ledger().phase(ID), Some(Phase::Done { .. })));
}

/// A rewrite another access sent is decided by its line and recorded as
/// replaced, so that access's receipt is kept or released when it serves
/// again. This access never sends it.
#[tokio::test]
async fn a_rewrite_another_access_sent_is_decided_by_its_line_and_recorded_as_replaced() {
	for applied in [true, false] {
		let rig = Rig::new(&format!("bot-rewrite-by-echo-{applied}"));
		posted(&rig, "reply-op").await;
		if applied {
			let line = rig.ledger().in_flight(ID).unwrap();
			let rooms = rig.rooms();
			let sent = Outgoing {
				conversation: &ConversationId::new("c1"),
				operation: "reply-op",
				text: ANSWER,
				does: &line.does,
			};
			rooms.send(&sent, rooms.base().await.unwrap()).await.unwrap();
		}
		recorded_as_sent(&rig).await;
		let (rooms, store) = (rig.rooms(), rig.store());
		let before = rig.calls().len();
		let env = core(&rooms, &store, rig.ledger(), BTreeSet::from(["reply-op".to_owned()]));
		let step = drive(&env, ID, &mut stop(), Mode::Deliver).await.unwrap();
		assert_eq!(step, Step::Finished);
		assert_eq!(
			rig.calls().len(),
			before,
			"the line was sent, kept, or released: {:?}",
			rig.calls()
		);
		let replaced: Vec<_> = rig
			.ledger()
			.replaced()
			.iter()
			.map(|held| held.operation.clone())
			.collect();
		assert_eq!(replaced, ["reply-op"], "{applied}");
		assert_eq!(
			rig.log().contains(crate::bot::words::MOVED_ON),
			!applied,
			"{}",
			rig.log()
		);
		let book = rig.rooms().book().unwrap();
		assert_eq!(book[0].text, if applied { ANSWER } else { "" }, "{book:?}");
	}
}

#[tokio::test]
async fn a_rewrite_the_session_refuses_for_good_goes_out_as_an_ordinary_line_with_the_same_text() {
	let rig = Rig::new("bot-rewrite-refused");
	posted(&rig, "reply-op").await;
	rig.faults("refused\n");
	deliver(&rig).await;
	let book = rig.rooms().book().unwrap();
	assert_eq!(book.len(), 2, "{book:?}");
	assert_eq!(book[0].text, "", "the refused rewrite changed the agent line");
	assert_eq!((book[1].text.as_str(), book[1].links.is_empty()), (ANSWER, true));
	assert!(matches!(rig.ledger().phase(ID), Some(Phase::Done { .. })));
	assert!(rig.log().contains(REWRITE_REFUSED), "{}", rig.log());
	assert!(rig.rooms().echo_reads().unwrap().is_empty());
}

#[tokio::test]
async fn an_agent_line_the_session_refuses_leaves_the_turn_without_one_and_the_turn_still_delivers() {
	let rig = Rig::new("bot-agent-refused");
	begun(&rig);
	rig.faults("refused\n");
	assert_eq!(settle(&rig).await, Settling::Settled);
	assert_eq!(
		rig.ledger().agent_line(ID),
		Some(&AgentLine::Without {
			replies: Spot::default()
		})
	);
	assert!(rig.log().contains(AGENT_LINE_LEFT), "{}", rig.log());
	reply(&rig, "reply-op");
	deliver(&rig).await;
	let book = rig.rooms().book().unwrap();
	assert_eq!(book.len(), 1, "{book:?}");
	assert_eq!((book[0].text.as_str(), book[0].links.is_empty()), (ANSWER, true));
	assert!(matches!(rig.ledger().phase(ID), Some(Phase::Done { .. })));
	assert!(
		!rig.log().contains("failure line"),
		"a refused agent line failed its turn: {}",
		rig.log()
	);
}

#[tokio::test]
async fn a_kept_agent_line_whose_number_is_unknown_leaves_the_turn_without_one() {
	let rig = Rig::new("bot-agent-unnumbered");
	begun(&rig);
	rig.faults("ok\nunnumbered\n");
	assert_eq!(settle(&rig).await, Settling::Settled);
	assert_eq!(
		rig.ledger().agent_line(ID),
		Some(&AgentLine::Without {
			replies: Spot::default()
		})
	);
	assert!(rig.log().contains(AGENT_LINE_LEFT));
	reply(&rig, "reply-op");
	deliver(&rig).await;
	let book = rig.rooms().book().unwrap();
	assert_eq!(book.len(), 2, "the reply rewrote a line it could not name: {book:?}");
	assert_eq!((book[0].text.as_str(), book[1].text.as_str()), ("", ANSWER));
}

#[tokio::test]
async fn a_sending_turn_settles_its_posting_agent_line_before_its_first_reply_line() {
	let rig = Rig::new("bot-agent-first");
	begun(&rig);
	reply(&rig, "reply-op");
	deliver(&rig).await;
	only_the_rewrite(&rig);
}

#[tokio::test]
async fn an_agent_line_waits_only_as_long_as_the_bound_while_the_access_is_not_active() {
	let rig = Rig::new("bot-agent-bound");
	begun(&rig);
	let (rooms, store) = (rig.rooms(), rig.store());
	let facts = Facts {
		access: Access::Paused,
		..Facts::default()
	};
	let env = Core::new(
		&rooms,
		&store,
		rig.ledger(),
		facts,
		BTreeSet::new(),
		Publishing::Nowhere,
	);
	let settling = settle_agent_line(&env, ID, &mut stop(), Some(Duration::from_millis(100)))
		.await
		.unwrap();
	assert_eq!(settling, Settling::Pending);
	assert!(rig.calls().is_empty(), "a send went out while the access was paused");
	let (halt, mut stopped) = watch::channel(true);
	let settling = settle_agent_line(&env, ID, &mut stopped, Some(Duration::from_secs(5)))
		.await
		.unwrap();
	assert_eq!(settling, Settling::Stopped);
	drop(halt);
}
