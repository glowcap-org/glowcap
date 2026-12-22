//! A bot whose agent is already running. The agent attends the bot, takes a
//! turn's prompt, shows a step, and answers, and an answer for a turn that
//! is over changes nothing. An agent that stops short fails its turn, in
//! the way it names, and an agent whose bot dies is told to stop.
use super::captp::World;
use super::rig::{Rig, WAIT};
use serde_json::{Value, json};
use std::{
	io::{BufRead, BufReader},
	process::{Child, Command, Stdio},
	sync::mpsc,
};

/// A running `bot attend`, ended when dropped, and the lines it wrote.
struct Attending {
	child: Child,
	lines: mpsc::Receiver<Value>,
}

impl Attending {
	fn start(dir: &std::path::Path) -> Self {
		let body = json!({"verb": "attend", "state": dir, "named": {}, "arguments": []}).to_string();
		let mut child = Command::new(env!("CARGO_BIN_EXE_rooms-bot"))
			.args(["control", &body])
			.stdout(Stdio::piped())
			.spawn()
			.expect("starting bot attend");
		let stdout = child.stdout.take().unwrap();
		let (send, lines) = mpsc::channel();
		std::thread::spawn(move || {
			for line in BufReader::new(stdout).lines().map_while(Result::ok) {
				let line = serde_json::from_str(&line).expect("bot attend writes JSON lines");
				if send.send(line).is_err() {
					return;
				}
			}
		});
		Self { child, lines }
	}

	fn next(&self, kind: &str) -> Value {
		let line = self
			.lines
			.recv_timeout(WAIT)
			.unwrap_or_else(|_| panic!("bot attend never wrote a {kind} line"));
		assert_eq!(line["kind"], kind, "{line}");
		line
	}
}

impl Drop for Attending {
	fn drop(&mut self) {
		// The test already reports its first failure.
		let _ = self.child.kill();
		let _ = self.child.wait();
	}
}

#[test]
fn attendance_ends_when_its_reader_goes_away() {
	let rig = Rig::new("bot-attend-unread");
	let body = json!({"verb": "attend", "state": rig.dir, "named": {}, "arguments": []}).to_string();
	let mut attend = Command::new(env!("CARGO_BIN_EXE_rooms-bot"))
		.args(["control", &body])
		.stdout(Stdio::piped())
		.stderr(Stdio::null())
		.spawn()
		.expect("starting bot attend");
	let mut first = String::new();
	let mut reader = BufReader::new(attend.stdout.take().unwrap());
	reader.read_line(&mut first).unwrap();
	assert!(first.contains("attending"), "{first}");
	drop(reader);
	let status = super::rig::eventually("bot attend to stop", || attend.try_wait().unwrap());
	assert!(!status.success());
}

#[test]
fn only_a_stale_socket_can_be_replaced() {
	let rig = Rig::new("bot-attend-lock");
	let directory = rig.dir.join("harness/external");
	let socket = directory.join("agent.sock");
	std::fs::create_dir_all(&directory).unwrap();
	std::fs::write(&socket, b"keep").unwrap();
	assert!(!rig.run("attend", json!({})).1);
	assert_eq!(std::fs::read(&socket).unwrap(), b"keep");
	std::fs::remove_file(&socket).unwrap();
	let first = Attending::start(&rig.dir);
	first.next("attending");
	assert!(!rig.run("attend", json!({})).1);
	drop(first);
	Attending::start(&rig.dir).next("attending");
}

#[test]
fn an_attending_agent_takes_a_turn_shows_a_step_and_answers_once() {
	let world = World::new("bot-external");
	let attending = Attending::start(&world.rig.dir);
	attending.next("attending");
	let bot = world.rig.serve_linked(
		&world.fixture.peers[0].link,
		json!({"harness": ["external"], "permission": ["full"], "extensions": ["installed"], "session-scope": ["bot"]}),
	);
	assert_eq!(world.rig.status()["agent"]["harness"], "external");

	world.dm("what should we test first?");
	let prompt = attending.next("prompt");
	assert_eq!(prompt["joins"], false, "{prompt}");
	let text = prompt["text"].as_str().unwrap();
	assert!(text.contains("what should we test first?"), "{text}");
	assert!(prompt["instructions"].as_str().is_some_and(|text| !text.is_empty()));
	assert!(prompt["env"]["GLOWCAP_ROOMS_TURN_FILE"].is_string(), "{prompt}");
	let id = prompt["id"].as_str().unwrap();

	let step = json!({"id": [id], "title": ["read the plan"], "text": ["three parts"]});
	assert!(world.rig.run("step", step).1);
	for refused in [json!({"id": ["no-turn"], "text": ["lost"]}), json!({"id": [id]})] {
		assert!(!world.rig.run("answer", refused.clone()).1, "{refused} was taken");
	}
	let answer = json!({"id": [id], "text": ["the handshake"]});
	assert!(world.rig.run("answer", answer.clone()).1);
	world.await_line("direct", "the handshake");

	world.dm("and next?");
	let next = attending.next("prompt");
	assert_ne!(next["id"], id);
	assert!(!world.rig.run("answer", answer).1, "a late answer was taken");
	assert!(
		world
			.rig
			.run("answer", json!({"id":[next["id"]],"text":["the second turn"]}))
			.1
	);
	world.await_line("direct", "the second turn");
	assert_eq!(world.count("direct", "the handshake"), 1);
	drop(attending);
	world.stopped(bot);
}

#[test]
fn a_turn_fails_with_the_reason_when_the_agent_stops_attending() {
	let world = World::new("bot-external-left");
	let attending = Attending::start(&world.rig.dir);
	attending.next("attending");
	let bot = world.rig.serve_linked(
		&world.fixture.peers[0].link,
		json!({"harness": ["external"], "permission": ["full"], "extensions": ["installed"], "session-scope": ["bot"]}),
	);
	world.dm("still there?");
	attending.next("prompt");
	drop(attending);
	super::rig::eventually("the bot to log why the turn failed", || {
		world
			.rig
			.log()
			.contains("the agent stopped attending this bot")
			.then_some(())
	});
	let second = Attending::start(&world.rig.dir);
	second.next("attending");
	world.stopped(bot);
}

#[test]
fn an_agent_that_stops_short_is_asked_once_more_and_takes_the_next_turn() {
	let world = World::new("bot-external-short");
	assert!(
		!world.rig.run("fail", json!({})).1,
		"a failure where nothing ever attended"
	);
	let attending = Attending::start(&world.rig.dir);
	attending.next("attending");
	let bot = world.rig.serve_linked(
		&world.fixture.peers[0].link,
		json!({"harness": ["external"], "permission": ["full"], "extensions": ["installed"], "session-scope": ["bot"]}),
	);
	assert!(world.rig.run("fail", json!({})).1, "a failure with no turn open");

	world.dm("what broke?");
	let prompt = attending.next("prompt");
	let id = prompt["id"].as_str().unwrap();
	// The agent has not begun this turn, so a failure leaves it open.
	assert!(world.rig.run("fail", json!({})).1);
	let thought = json!({"id": [id], "text": ["the log names one test"]});
	assert!(
		world.rig.run("thought", thought).1,
		"a failure ended a turn the agent had not begun"
	);
	assert!(world.rig.run("fail", json!({})).1);
	super::rig::eventually("the bot to log why the turn failed", || {
		world
			.rig
			.log()
			.contains("the agent stopped before it answered")
			.then_some(())
	});
	// The bot asks once more, as it does of any agent that stopped.
	let again = attending.next("prompt");
	assert!(again["text"].as_str().unwrap().contains("what broke?"), "{again}");
	assert_ne!(again["id"], id);
	let late = json!({"id": [id], "text": ["too late"]});
	assert!(
		!world.rig.run("answer", late).1,
		"an answer for the failed run was taken"
	);
	// An error can stop the agent as it reads the prompt, before it shows
	// anything, and its failure says so.
	let errored = json!({"unbegun": [], "text": ["the model refused"]});
	assert!(world.rig.run("fail", errored).1);
	super::rig::eventually("the bot to post that it could not answer", || {
		world
			.seen()
			.iter()
			.any(|line| line.kind == "direct" && line.text.starts_with(super::words::COULD_NOT_ANSWER))
			.then_some(())
	});
	// The reason is the operator's. The conversation is told only that
	// the bot could not answer.
	assert!(world.rig.log().contains("the model refused"), "{}", world.rig.log());
	let seen = world.seen();
	assert!(
		!seen.iter().any(|line| line.text.contains("the model refused")),
		"{seen:?}"
	);

	world.dm("and now?");
	let next = attending.next("prompt");
	assert!(next["text"].as_str().unwrap().contains("and now?"), "{next}");
	assert!(
		world
			.rig
			.run("answer", json!({"id":[next["id"]],"text":["back again"]}))
			.1
	);
	world.await_line("direct", "back again");
	assert_eq!(world.count("direct", "too late"), 0);
	drop(attending);
	assert!(
		world.rig.run("fail", json!({})).1,
		"an agent that attended and left has no turn to fail"
	);
	world.stopped(bot);
}

#[test]
fn an_agent_that_names_its_failure_is_not_asked_again() {
	let world = World::new("bot-external-kind");
	let attending = Attending::start(&world.rig.dir);
	attending.next("attending");
	let bot = world.rig.serve_linked(
		&world.fixture.peers[0].link,
		json!({"harness": ["external"], "permission": ["full"], "session-scope": ["bot"]}),
	);
	assert!(
		!world.rig.run("fail", json!({"kind": ["unsupported-session-scope"]})).1,
		"a kind only the bot finds was taken"
	);
	world.dm("what broke?");
	attending.next("prompt");
	let limited = json!({"unbegun": [], "kind": ["usage-limit"], "text": ["429 from the provider"]});
	assert!(world.rig.run("fail", limited).1);
	let line = "I could not answer that: the agent hit a usage limit.";
	world.await_line("direct", line);
	assert_eq!(world.rig.status()["status"]["unanswered"]["kind"], "usage-limit");
	assert!(world.rig.log().contains("429 from the provider"), "{}", world.rig.log());

	// The next prompt is the next message, so the failed one was not sent again.
	world.dm("and now?");
	let next = attending.next("prompt");
	assert!(next["text"].as_str().unwrap().contains("and now?"), "{next}");
	assert!(!next["text"].as_str().unwrap().contains("what broke?"), "{next}");
	assert_eq!(world.count("direct", line), 1);
	drop(attending);
	world.stopped(bot);
}

#[test]
fn an_agent_is_told_to_stop_when_its_bot_dies_with_the_turn_open() {
	let world = World::new("bot-external-bot-died");
	let attending = Attending::start(&world.rig.dir);
	attending.next("attending");
	let mut bot = world.rig.serve_linked(
		&world.fixture.peers[0].link,
		json!({"harness": ["external"], "permission": ["full"], "extensions": ["installed"], "session-scope": ["bot"]}),
	);
	world.dm("are you there?");
	let prompt = attending.next("prompt");
	bot.kill();
	bot.process.wait();
	assert_eq!(attending.next("stop")["id"], prompt["id"]);
}

#[test]
fn a_turn_fails_with_the_reason_when_no_agent_attends() {
	let world = World::new("bot-external-alone");
	let bot = world.rig.serve_linked(
		&world.fixture.peers[0].link,
		json!({"harness": ["external"], "permission": ["full"], "extensions": ["installed"], "session-scope": ["bot"]}),
	);
	world.dm("anyone there?");
	super::rig::eventually("the bot to log why the turn failed", || {
		world.rig.log().contains("no agent attends this bot").then_some(())
	});
	super::rig::eventually("the bot to say nobody answers for it", || {
		(world.count_starting("direct", "I could not answer that: no agent is answering for this bot") == 1)
			.then_some(())
	});
	assert_eq!(world.rig.status()["status"]["unanswered"]["kind"], "unattended");
	assert_eq!(world.rig.log().matches("no agent attends this bot").count(), 1);
	world.stopped(bot);
}
