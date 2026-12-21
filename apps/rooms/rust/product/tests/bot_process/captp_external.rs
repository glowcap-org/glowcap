//! A bot whose agent is already running. The agent attends the bot, takes a
//! turn's prompt, shows a step, and answers, and an answer for a turn that
//! is over changes nothing.
use super::captp::World;
use super::rig::WAIT;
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
fn an_attending_agent_takes_a_turn_shows_a_step_and_answers_once() {
	let world = World::new("bot-external");
	let attending = Attending::start(&world.rig.dir);
	attending.next("attending");
	let bot = world.rig.serve_linked(
		&world.fixture.peers[0].link,
		json!({"harness": ["external"], "permission": ["full"], "session-scope": ["bot"]}),
	);
	assert_eq!(world.rig.status()["agent"]["harness"], "external");

	world.dm("what should we test first?");
	let prompt = attending.next("prompt");
	assert_eq!(prompt["joins"], false, "{prompt}");
	let text = prompt["text"].as_str().unwrap();
	assert!(text.contains("what should we test first?"), "{text}");
	assert!(prompt["instructions"].as_str().is_some_and(|text| !text.is_empty()));
	assert!(prompt["env"]["GLOWCAP_ROOMS_TURN_FILE"].is_string(), "{prompt}");
	let turn = prompt["turn"].as_str().unwrap();

	let step = json!({"turn": [turn], "title": ["read the plan"], "text": ["three parts"]});
	assert!(world.rig.run("step", step).1);
	for refused in [json!({"turn": ["no-turn"], "text": ["lost"]}), json!({"turn": [turn]})] {
		assert!(!world.rig.run("answer", refused.clone()).1, "{refused} was taken");
	}
	let answer = json!({"turn": [turn], "text": ["the handshake"]});
	assert!(world.rig.run("answer", answer.clone()).1);
	world.await_line("direct", "the handshake");

	assert!(!world.rig.run("answer", answer).1, "a second answer was taken");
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
		json!({"harness": ["external"], "permission": ["full"], "session-scope": ["bot"]}),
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
fn a_turn_fails_with_the_reason_when_no_agent_attends() {
	let world = World::new("bot-external-alone");
	let bot = world.rig.serve_linked(
		&world.fixture.peers[0].link,
		json!({"harness": ["external"], "permission": ["full"], "session-scope": ["bot"]}),
	);
	world.dm("anyone there?");
	super::rig::eventually("the bot to log why the turn failed", || {
		world.rig.log().contains("no agent attends this bot").then_some(())
	});
	world.stopped(bot);
}
