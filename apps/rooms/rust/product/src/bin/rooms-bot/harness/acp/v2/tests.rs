//! The client's side of whole runs, from the lines an ACP version 2 adapter
//! writes.
use super::*;
use crate::bot::harness::{
	Act, Edit, Step, Tool,
	acp::run::testing::{self, OLD, Run, SESSION, setup},
};

impl Run {
	fn state(&mut self, state: &str) -> (Vec<Signal>, Vec<Value>) {
		self.update(json!({"sessionUpdate": "state_update", "state": state}))
	}

	fn ended(&mut self, reason: &str) -> (Vec<Signal>, Vec<Value>) {
		self.update(json!({"sessionUpdate": "state_update", "state": "idle", "stopReason": reason}))
	}

	/// The adapter echoes the prompt it inserted as `message`, whole or as a
	/// chunk.
	fn echo(&mut self, kind: &str, message: &str) {
		let words = json!({"type": "text", "text": "words"});
		let content = if kind == "user_message" { json!([words]) } else { words };
		self.update(json!({"sessionUpdate": kind, "messageId": message, "content": content}));
	}

	/// The adapter answers prompt `id` as `message` and then echoes it.
	fn inserted(&mut self, id: u64, message: &str) {
		self.respond(id, json!({"messageId": message}));
		self.echo("user_message", message);
	}

	fn chunk(&mut self, message: &str, text: &str) -> Vec<Signal> {
		self.update(json!({"sessionUpdate": "agent_message_chunk", "messageId": message,
			"content": {"type": "text", "text": text}}))
			.0
	}
}

/// An `initialize` answer that offers a system prompt and, when `steers`,
/// prompt delivery's `steer`.
fn initialized(steers: bool) -> Value {
	let mut session = json!({"systemPrompt": {}});
	if steers {
		session["prompt"] = json!({"delivery": {"steer": {}, "queue": {}}});
	}
	json!({"protocolVersion": 2, "info": {"name": "agent", "version": "1"}, "capabilities": {"session": session}})
}

/// A run whose first prompt is inserted as `u1` and whose work is running.
fn working(steers: bool) -> Run {
	let (mut run, _) = Run::open(setup());
	run.respond(0, initialized(steers));
	run.respond(1, json!({"sessionId": SESSION}));
	run.inserted(2, "u1");
	run.state("running");
	run
}

fn prose(text: &str) -> Signal {
	Signal::Step(Step::of(Act::Prose(text.into())))
}

#[test]
fn a_fresh_run_starts_opens_prompts_and_settles_when_its_work_ends() {
	let (mut run, initialize) = Run::open(setup());
	assert_eq!(initialize["method"], "initialize");
	assert_eq!(initialize["params"]["protocolVersion"], 2);
	assert_eq!(initialize["params"]["info"]["name"], "rooms-bot");
	assert_eq!(
		initialize["params"]["capabilities"],
		json!({"elicitation": {"form": {}}}),
		"the bot asks a person only in a form it can show"
	);

	let (_, lines) = run.respond(0, initialized(false));
	assert_eq!(lines[0]["method"], "session/new");
	assert_eq!(
		lines[0]["params"],
		json!({"cwd": "/w", "mcpServers": [],
			"systemPrompt": {"mode": "append", "content": [{"type": "text", "text": "Be brief."}]}})
	);
	let (signals, lines) = run.respond(1, json!({"sessionId": SESSION}));
	assert_eq!(signals, [Signal::Session(SESSION.into())]);
	assert_eq!(
		lines[0]["params"],
		json!({"sessionId": SESSION, "prompt": [{"type": "text", "text": "hello"}]})
	);

	run.inserted(2, "u1");
	assert!(!run.client.settled(), "an inserted prompt's work has not ended");
	run.state("running");
	assert_eq!(run.chunk("a1", "Hi "), [prose("Hi ")]);
	run.chunk("a1", "there. ");
	run.chunk("a2", "Bye.");
	let (signals, lines) = run.ended("end_turn");
	assert_eq!(
		signals,
		[Signal::Final("Hi there.\n\nBye.".into())],
		"each message is a paragraph"
	);
	assert_eq!(lines, Vec::<Value>::new(), "the adapter exits when its input closes");
	assert!(run.client.settled());

	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [], "a repeated idle is no new end");
}

#[test]
fn work_ends_only_at_an_idle_after_another_state() {
	let (mut run, _) = Run::open(setup());
	run.respond(0, initialized(false));
	run.respond(1, json!({"sessionId": SESSION}));
	run.inserted(2, "u1");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [], "an idle the session was already in ends nothing");
	assert!(!run.client.settled());
	run.state("requires_action");
	run.state("running");
	run.chunk("a1", "Done.");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final("Done.".into())]);
	assert!(run.client.settled());
}

#[test]
fn a_prompt_answered_after_its_work_ended_lets_held_words_start_new_work() {
	for echo in ["user_message", "user_message_chunk"] {
		answered_after_its_work_ended(echo);
	}
}

fn answered_after_its_work_ended(echo: &str) {
	let (mut run, _) = Run::open(setup());
	run.respond(0, initialized(false));
	run.respond(1, json!({"sessionId": SESSION}));
	run.state("running");
	run.echo(echo, "u1");
	run.chunk("a1", "Done.");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final("Done.".into())]);
	assert!(!run.client.settled(), "the prompt is not answered yet");
	assert_eq!(
		run.say("next"),
		Vec::<Value>::new(),
		"a prompt still owed holds new words"
	);
	let (signals, lines) = run.respond(2, json!({"messageId": "u1"}));
	assert_eq!(signals, []);
	assert_eq!(
		lines[0]["params"],
		json!({"sessionId": SESSION, "prompt": [{"type": "text", "text": "next"}]}),
		"the answer leaves the session quiet, so held words start new work"
	);
}

#[test]
fn an_adapter_that_speaks_version_one_or_offers_no_sessions_or_system_prompt_is_refused() {
	let (mut run, _) = Run::open(setup());
	let (signals, lines) = run.respond(0, json!({"protocolVersion": 1, "agentCapabilities": {}}));
	assert_eq!(
		signals,
		[Signal::Failure(
			FailureKind::Declined,
			"the adapter speaks ACP version 1, and the bot speaks version 2".into()
		)]
	);
	assert_eq!(lines, Vec::<Value>::new());
	assert!(run.client.settled());

	let (mut run, _) = Run::open(setup());
	let (signals, _) = run.refuse(0, -32022, "unsupported protocol version");
	assert_eq!(
		signals,
		[Signal::Failure(
			FailureKind::Declined,
			"unsupported protocol version".into()
		)],
		"a version the adapter refuses is refused again on a second try"
	);

	let (mut run, _) = Run::open(setup());
	let (signals, _) = run.respond(0, json!({"protocolVersion": 2, "capabilities": {}}));
	assert_eq!(
		signals,
		[Signal::Failure(
			FailureKind::Declined,
			"the adapter offers no sessions".into()
		)]
	);

	let (mut run, _) = Run::open(setup());
	let (signals, _) = run.respond(0, json!({"protocolVersion": 2, "capabilities": {"session": {}}}));
	assert!(matches!(&signals[..], [Signal::Failure(FailureKind::Declined, _)]));
}

#[test]
fn a_stored_session_is_resumed_without_replay_and_a_failed_resume_names_nothing_the_agent_did() {
	let (mut run, _) = Run::open(Setup {
		resume: Some(OLD.into()),
		..setup()
	});
	let (_, lines) = run.respond(0, initialized(false));
	assert_eq!(lines[0]["method"], "session/resume");
	assert_eq!(lines[0]["params"]["sessionId"], OLD);
	assert_eq!(lines[0]["params"].get("replayFrom"), None);

	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [], "a resume's snapshot describes no work of this run");
	let (signals, lines) = run.respond(1, json!({}));
	assert_eq!(signals, [Signal::Session(OLD.into())]);
	assert_eq!(lines[0]["method"], "session/prompt");
	assert_eq!(
		lines[0]["params"].get("delivery"),
		None,
		"an idle session takes a plain prompt"
	);

	let (mut run, _) = Run::open(Setup {
		resume: Some(OLD.into()),
		..setup()
	});
	run.respond(0, initialized(false));
	let (signals, _) = run.refuse(1, -32002, "no such session");
	assert_eq!(
		signals,
		[Signal::Failure(
			FailureKind::Crash,
			format!("resuming session {OLD} failed: no such session")
		)]
	);
}

#[test]
fn only_a_missing_session_refuses_a_resume_as_a_crash_and_any_other_refusal_keeps_the_session() {
	let (mut run, _) = Run::open(Setup {
		resume: Some(OLD.into()),
		..setup()
	});
	run.respond(0, initialized(false));
	let (signals, _) = run.refuse(1, -32603, "pi did not start");
	assert_eq!(
		signals,
		[
			Signal::Session(OLD.into()),
			Signal::Failure(FailureKind::Crash, "pi did not start".into())
		],
		"the stored session is still the one to resume"
	);

	let (mut run, _) = Run::open(Setup {
		resume: Some(OLD.into()),
		..setup()
	});
	run.respond(0, initialized(false));
	let (signals, _) = run.refuse(1, -32002, "no such session");
	assert!(
		matches!(signals.as_slice(), [Signal::Failure(FailureKind::Crash, detail)] if detail.starts_with("resuming session")),
		"a missing session names no session to keep: {signals:?}"
	);
}

#[test]
fn a_resume_that_reports_unknown_keeps_the_session_idle() {
	let (mut run, _) = Run::open(Setup {
		resume: Some(OLD.into()),
		..setup()
	});
	run.respond(0, initialized(false));
	run.state("unknown");
	let (_, lines) = run.respond(1, json!({}));
	assert_eq!(
		lines[0]["method"], "session/prompt",
		"a new session is idle until it says otherwise"
	);
}

#[test]
fn a_session_resumed_busy_is_steered_or_waited_for_and_its_own_work_answers_nothing() {
	for steers in [true, false] {
		let (mut run, _) = Run::open(Setup {
			resume: Some(OLD.into()),
			..setup()
		});
		run.respond(0, initialized(steers));
		run.state("running");
		let (_, lines) = run.respond(1, json!({}));
		run.chunk("a0", "Earlier work.");
		if steers {
			assert_eq!(lines[0]["params"]["delivery"], "steer");
			let (signals, _) = run.ended("error");
			assert_eq!(
				signals,
				[],
				"work that ends before taking the steer is not the run's, even when it fails"
			);
			run.echo("user_message", "u1");
			run.respond(2, json!({"messageId": "u1"}));
		} else {
			assert_eq!(lines, Vec::<Value>::new(), "a busy session holds the prompt");
			run.echo("user_message", "m0");
			let (signals, lines) = run.ended("error");
			assert_eq!(
				signals,
				[],
				"work the agent began on its own is not the run's, even with a user message of its own"
			);
			assert_eq!(lines[0]["params"]["prompt"][0]["text"], "hello");
			run.inserted(2, "u1");
		}
		run.state("running");
		run.chunk("a1", "Mine.");
		let (signals, _) = run.ended("end_turn");
		assert_eq!(signals, [Signal::Final("Mine.".into())]);
	}
}

#[test]
fn words_said_while_the_agent_works_steer_it_where_the_adapter_steers() {
	let mut run = working(true);
	let lines = run.say("also this");
	assert_eq!(
		lines[0]["params"],
		json!({"sessionId": SESSION, "delivery": "steer", "prompt": [{"type": "text", "text": "also this"}]})
	);
	let lines = run.say("and this");
	assert_eq!(
		lines[0]["params"]["delivery"], "steer",
		"steers go out in the order said"
	);
	run.inserted(3, "u2");
	run.inserted(4, "u3");
	run.chunk("a1", "All three.");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final("All three.".into())]);
	assert!(run.client.settled());
}

#[test]
fn words_said_while_the_agent_works_go_as_a_plain_prompt_to_an_adapter_known_to_steer_one() {
	let (mut run, _) = Run::open(Setup {
		steers_busy: true,
		..setup()
	});
	run.respond(0, initialized(false));
	run.respond(1, json!({"sessionId": SESSION}));
	run.inserted(2, "u1");
	run.state("running");
	let lines = run.say("also this");
	assert_eq!(
		lines[0]["params"],
		json!({"sessionId": SESSION, "prompt": [{"type": "text", "text": "also this"}]}),
		"no delivery the adapter did not advertise"
	);
	run.inserted(3, "u2");
	run.chunk("a1", "Both.");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final("Both.".into())]);
	assert!(run.client.settled());
}

#[test]
fn a_steer_the_work_ends_before_taking_starts_the_next_work() {
	let mut run = working(true);
	run.say("also this");
	run.chunk("a1", "First.");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final("First.".into())]);
	assert!(!run.client.settled(), "the steer is not inserted yet");
	run.inserted(3, "u2");
	assert!(!run.client.settled(), "the steer's work has not ended");
	run.state("running");
	run.chunk("a2", "Second.");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final("Second.".into())]);
	assert!(run.client.settled());

	// The answer to a steer may come before the end of the work that never
	// took it, and the steer still joins the next work.
	let (mut run, _) = Run::open(Setup {
		resume: Some(OLD.into()),
		..setup()
	});
	run.respond(0, initialized(true));
	run.state("running");
	run.respond(1, json!({}));
	run.chunk("a0", "Earlier work.");
	run.respond(2, json!({"messageId": "u1"}));
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [], "the work the agent began is not the run's");
	assert!(!run.client.settled(), "the steer's work has not begun");
	run.state("running");
	run.echo("user_message", "u1");
	run.chunk("a1", "Mine.");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final("Mine.".into())]);
	assert!(run.client.settled());
}

#[test]
fn words_said_while_the_agent_works_wait_for_its_work_to_end_where_the_adapter_does_not_steer() {
	let mut run = working(false);
	assert_eq!(run.say("one"), Vec::<Value>::new());
	assert_eq!(run.say("two"), Vec::<Value>::new());
	let (signals, lines) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final(String::new())]);
	assert_eq!(
		lines[0]["params"],
		json!({"sessionId": SESSION, "prompt": [{"type": "text", "text": "one"}]})
	);
	assert_eq!(lines.len(), 1, "one prompt starts one work");
	run.inserted(3, "u2");
	run.state("running");
	let (_, lines) = run.ended("end_turn");
	assert_eq!(lines[0]["params"]["prompt"][0]["text"], "two");
	run.inserted(4, "u3");
	run.state("running");
	run.ended("end_turn");
	assert!(run.client.settled());
}

#[test]
fn work_ends_by_its_stop_reason_and_an_error_names_its_own_failure() {
	for (update, failure) in [
		(
			json!({"stopReason": "refusal"}),
			(FailureKind::Declined, "the agent refused the request"),
		),
		(
			json!({"stopReason": "cancelled"}),
			(FailureKind::Declined, "the turn was cancelled"),
		),
		(
			json!({"stopReason": "error", "error": {"code": -32000, "message": "sign in"}}),
			(FailureKind::SignIn, "sign in"),
		),
		(
			json!({"stopReason": "error", "error": {"code": -32603, "message": "boom"}}),
			(FailureKind::Crash, "boom"),
		),
		(
			json!({"stopReason": "error", "error": null}),
			(FailureKind::Crash, "the agent's work failed"),
		),
		(
			json!({"stopReason": "error"}),
			(FailureKind::Crash, "the agent's work failed"),
		),
	] {
		let mut run = working(false);
		run.say("held");
		let mut update = update.clone();
		update["sessionUpdate"] = json!("state_update");
		update["state"] = json!("idle");
		let (signals, lines) = run.update(update);
		assert_eq!(signals, [Signal::Failure(failure.0, failure.1.into())]);
		assert_eq!(lines, Vec::<Value>::new(), "a failure answers what is held");
		assert!(run.client.settled());
	}

	let mut run = working(false);
	run.chunk("a1", "Done.");
	let (signals, _) = run.state("idle");
	assert_eq!(
		signals,
		[Signal::Final("Done.".into())],
		"work that reports no stop reason ends at its answer"
	);
}

#[test]
fn a_refused_prompt_fails_the_turn_and_refused_params_decline_it() {
	let mut run = working(true);
	run.say("also this");
	let (signals, lines) = run.refuse(3, -32602, "delivery not offered");
	assert_eq!(
		signals,
		[Signal::Failure(FailureKind::Declined, "delivery not offered".into())]
	);
	assert_eq!(lines[0]["method"], "session/cancel", "the turn's work is cancelled");
	assert!(!run.client.settled());
	let (signals, _) = run.ended("cancelled");
	assert_eq!(signals, [], "the failed turn has already ended");
	assert!(run.client.settled());
	assert!(run.client.ready());

	let mut run = working(true);
	run.say("also this");
	let (signals, _) = run.refuse(3, -32603, "boom");
	assert_eq!(signals, [Signal::Failure(FailureKind::Crash, "boom".into())]);

	let (mut run, _) = Run::open(setup());
	run.respond(0, initialized(false));
	run.respond(1, json!({"sessionId": SESSION}));
	let (signals, _) = run.respond(2, json!({}));
	assert_eq!(
		signals,
		[Signal::Failure(
			FailureKind::Crash,
			"the adapter inserted a prompt with no message id".into()
		)]
	);
}

#[test]
fn a_permission_request_is_answered_and_an_unread_line_fails_a_run_that_waits() {
	let mut run = working(false);
	let (_, lines) = run.read(
		json!({"jsonrpc": "2.0", "id": "p1", "method": "session/request_permission",
		"params": {"sessionId": SESSION, "title": "Run ls",
			"options": [{"optionId": "yes", "name": "Yes", "kind": "allow_once"}]}}),
	);
	assert_eq!(
		lines[0]["result"],
		json!({"outcome": {"outcome": "selected", "optionId": "yes"}})
	);
	let (signals, lines) =
		run.read(json!({"jsonrpc": "2.0", "method": "$/cancel_request", "params": {"requestId": "p1"}}));
	assert_eq!(
		(signals, lines),
		(Vec::new(), Vec::new()),
		"the bot answered the request it names"
	);
	let (signals, _) = run.read(json!({"jsonrpc": "2.0", "id": null, "error": {"code": -32700, "message": "bad"}}));
	assert_eq!(
		signals,
		[Signal::Failure(
			FailureKind::Crash,
			"the adapter could not read what the bot sent: bad".into()
		)]
	);
}

/// A line that is not a JSON object is answered as an unreadable request,
/// and one that is no message the client knows is answered by its id.
#[test]
fn a_malformed_line_is_answered_as_unreadable() {
	let mut run = working(false);
	for (line, id, code) in [
		("{not json", Value::Null, -32700),
		("[1, 2]", Value::Null, -32600),
		(r#"{"jsonrpc": "2.0", "id": "x", "params": {}}"#, json!("x"), -32600),
	] {
		let out = run.client.read(line);
		assert!(out.signals.is_empty(), "{line}: {:?}", out.signals);
		let answers: Vec<Value> = out
			.lines
			.iter()
			.map(|line| serde_json::from_str(line).unwrap())
			.collect();
		assert_eq!(answers.len(), 1, "{line}");
		assert_eq!(
			(&answers[0]["id"], &answers[0]["error"]["code"]),
			(&id, &json!(code)),
			"{line}"
		);
	}
}

#[test]
fn a_subagent_session_says_nothing_about_the_run() {
	let mut run = working(false);
	run.update_in("c1", json!({"sessionUpdate": "state_update", "state": "running"}));
	run.update_in(
		"c1",
		json!({"sessionUpdate": "user_message", "messageId": "c0",
		"content": [{"type": "text", "text": "Look."}]}),
	);
	run.update_in(
		"c1",
		json!({"sessionUpdate": "agent_message_chunk", "messageId": "c2",
		"content": {"type": "text", "text": "Child."}}),
	);
	let (signals, _) = run.update_in(
		"c1",
		json!({"sessionUpdate": "state_update", "state": "idle",
		"stopReason": "error"}),
	);
	assert_eq!(signals, [], "a child's idle ends nothing of the run's");
	run.chunk("a1", "Mine.");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final("Mine.".into())]);
}

#[test]
fn a_steer_into_work_the_agent_began_answers_with_what_follows_it() {
	let (mut run, _) = Run::open(Setup {
		resume: Some(OLD.into()),
		..setup()
	});
	run.respond(0, initialized(true));
	run.state("running");
	run.respond(1, json!({}));
	run.chunk("a0", "Earlier work.");
	run.echo("user_message", "u1");
	run.chunk("a1", "Mine.");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final("Mine.".into())]);
	let (signals, _) = run.respond(2, json!({"messageId": "u1"}));
	assert_eq!(signals, []);
	assert!(run.client.settled());

	// The adapter may answer the prompt before it echoes it.
	let (mut run, _) = Run::open(Setup {
		resume: Some(OLD.into()),
		..setup()
	});
	run.respond(0, initialized(true));
	run.state("running");
	run.respond(1, json!({}));
	run.chunk("a0", "Earlier work.");
	run.respond(2, json!({"messageId": "u1"}));
	run.echo("user_message", "u1");
	run.chunk("a1", "Mine.");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final("Mine.".into())]);
	assert!(run.client.settled());
}

#[test]
fn an_unknown_state_keeps_the_last_state_known() {
	let mut run = working(false);
	run.state("unknown");
	run.chunk("a1", "Done.");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(
		signals,
		[Signal::Final("Done.".into())],
		"work known to run ends at idle"
	);

	let (mut run, _) = Run::open(setup());
	run.respond(0, initialized(false));
	run.respond(1, json!({"sessionId": SESSION}));
	run.inserted(2, "u1");
	run.state("unknown");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [], "an idle session that lost sight of nothing ran nothing");
	assert!(!run.client.settled());
}

#[test]
fn an_update_without_a_session_id_changes_nothing() {
	let (mut run, _) = Run::open(setup());
	let (signals, _) = run.read(json!({"jsonrpc": "2.0", "method": "session/update",
		"params": {"update": {"sessionUpdate": "usage_update", "used": 1, "size": 2}}}));
	assert_eq!(signals, [], "no session is open, so an update naming none is nobody's");
}

mod model;
mod thread;
mod work;
