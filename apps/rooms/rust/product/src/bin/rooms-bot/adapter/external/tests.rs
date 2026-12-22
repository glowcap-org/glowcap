use super::{wire::MAX_TEXT_BYTES, *};
use crate::bot::adapter::plug::System;
use crate::bot::adapter::plug::SystemMode;
use crate::bot::harness::acp::refusal_kind;

fn full() -> Options {
	Options {
		permission: Permission::Full,
		extensions: Extensions::Installed,
		sessions: Some("/w/bot/harness/external/c1".into()),
		..Options::default()
	}
}

fn open(resume: Option<&str>) -> Open {
	Open {
		cwd: "/w/bot/work".into(),
		system: Some(System {
			text: "be brief".into(),
			mode: SystemMode::Append,
		}),
		resume: resume.map(str::to_owned),
		servers: json!([]),
		client: json!({}),
	}
}

/// A plug whose session connected under the key `k`.
fn connected() -> External {
	let mut plug = External::new(full());
	plug.start(&open(None)).unwrap();
	plug.read(r#"{"key":"k"}"#);
	plug
}

fn shown(out: &Out) -> Value {
	let line: Value = serde_json::from_str(&out.lines[0]).unwrap();
	line["show"].clone()
}

/// What the plug does with `command`, which its session numbered `request`.
fn sent(plug: &mut External, request: u64, command: Value) -> Out {
	plug.read(&json!({"request": request, "command": command}).to_string())
}

fn result(out: &Out) -> Value {
	let line: Value = serde_json::from_str(out.lines.last().unwrap()).unwrap();
	line["reply"].clone()
}

#[test]
fn the_socket_is_beside_the_sessions() {
	let start = External::new(full()).start(&open(None)).unwrap();
	let Endpoint::Socket { path, .. } = start else {
		panic!("expected a socket")
	};
	assert_eq!(path, Path::new("/w/bot/harness/external/agent.sock"));
	assert_eq!(
		directory_of(Path::new("/w/bot")).join(SOCKET),
		Path::new("/w/bot/harness/external/agent.sock")
	);
}

#[test]
fn a_safe_run_and_a_bare_agent_are_refused_before_anything_starts() {
	let bare = Options {
		extensions: Extensions::None,
		..full()
	};
	assert_eq!(
		External::new(bare).start(&open(None)).unwrap_err().message,
		LOADS_ITS_OWN
	);
	let safe = Options {
		permission: Permission::Safe,
		..full()
	};
	assert_eq!(External::new(safe).start(&open(None)).unwrap_err().message, UNCONFINED);
}

#[test]
fn opening_waits_for_a_key_and_preserves_a_resumed_session_id() {
	let mut new = External::new(full());
	new.start(&open(None)).unwrap();
	let opened = |session: &str| {
		vec![Event::Opened {
			session: session.into(),
			options: json!([]),
			commands: None,
		}]
	};
	assert_eq!(new.read(r#"{"key":"k"}"#).events, opened("k"));
	let mut resumed = External::new(full());
	resumed.start(&open(Some("earlier"))).unwrap();
	assert_eq!(resumed.read(r#"{"key":"k2"}"#).events, opened("earlier"));
}

#[test]
fn a_prompt_starts_a_turn_and_a_second_one_joins_it() {
	let mut plug = connected();
	let first = plug.prompt(7, "hello");
	assert_eq!(first.events, [Event::Taken(7)]);
	assert_eq!(
		shown(&first),
		json!({"kind": "prompt", "id": "k.1", "text": "hello", "joins": false, "instructions": "be brief", "env": {}})
	);
	let second = plug.prompt(8, "and this");
	assert_eq!(
		shown(&second),
		json!({"kind": "prompt", "id": "k.2", "text": "and this", "joins": true, "env": {}})
	);
}

#[test]
fn an_answer_that_predates_a_follow_up_is_refused_and_the_turn_stays_open() {
	let mut plug = connected();
	plug.prompt(1, "go");
	plug.prompt(2, "and this");
	let early = sent(&mut plug, 1, json!({"verb":"answer","id":"k.1","text":"done"}));
	assert!(early.events.is_empty());
	assert_eq!(result(&early)["outcome"]["invalid"], JOINED);
	let step = sent(&mut plug, 2, json!({"verb":"step","id":"k.1","title":"t","text":""}));
	assert_eq!(result(&step), json!({"request": 2, "outcome": "taken"}));
	let answer = sent(&mut plug, 3, json!({"verb":"answer","id":"k.2","text":"both"}));
	assert_eq!(answer.events.last(), Some(&Event::Idle(Stop::EndTurn)));
	let other = sent(&mut plug, 4, json!({"verb":"answer","id":"j.2","text":"x"}));
	assert_eq!(result(&other), json!({"request": 4, "outcome": "over"}));
}

#[test]
fn a_session_takes_one_key_and_a_title_counts_toward_the_text_limit() {
	let mut plug = connected();
	plug.prompt(1, "go");
	assert!(plug.read(r#"{"key":"other"}"#).lines.is_empty());
	let rekey = sent(&mut plug, 1, json!({"verb":"answer","id":"other.1","text":"x"}));
	assert_eq!(result(&rekey), json!({"request": 1, "outcome": "over"}));
	let long = json!({"verb": "step", "id": "k.1", "title": "t".repeat(MAX_TEXT_BYTES), "text": "x"});
	assert_eq!(result(&sent(&mut plug, 2, long))["outcome"]["invalid"], TOO_LONG);
}

#[test]
fn a_step_shows_on_the_turn_and_an_answer_ends_it() {
	let mut plug = connected();
	plug.prompt(1, "go");
	let step = sent(
		&mut plug,
		4,
		json!({"verb":"step","id":"k.1","title":"read the plan","text":"three parts"}),
	);
	assert_eq!(result(&step), json!({"request": 4, "outcome": "taken"}));
	assert_eq!(step.events.len(), 1);
	let answer = sent(&mut plug, 5, json!({"verb":"answer","id":"k.1","text":"done"}));
	assert_eq!(
		result(&answer),
		json!({"request": 5, "outcome": "taken", "ended": true})
	);
	assert_eq!(answer.events.last(), Some(&Event::Idle(Stop::EndTurn)));
	assert_eq!(shown(&plug.prompt(2, "again"))["id"], "k.2");
}

#[test]
fn an_answer_for_a_turn_that_is_over_is_refused_with_no_effect() {
	let mut plug = connected();
	plug.prompt(1, "go");
	let stopped = plug.cancel();
	assert_eq!(stopped.events, [Event::Idle(Stop::Cancelled)]);
	assert_eq!(shown(&stopped), json!({"kind": "stop", "id": "k.1"}));
	let late = sent(&mut plug, 9, json!({"verb":"answer","id":"k.1","text":"late"}));
	assert!(late.events.is_empty());
	assert_eq!(result(&late), json!({"request": 9, "outcome": "over"}));
	plug.prompt(2, "next");
	let stale = sent(&mut plug, 10, json!({"verb":"answer","id":"k.1","text":"late"}));
	assert!(stale.events.is_empty());
	assert!(plug.cancel().events == [Event::Idle(Stop::Cancelled)]);
	assert!(plug.close().events.is_empty());
}

#[test]
fn disconnect_reports_that_the_agent_stopped_attending() {
	let mut plug = connected();
	let ended = plug.exited(None, "");
	assert_eq!(ended.message, "the agent stopped attending this bot");
	assert_eq!(refusal_kind(&ended), FailureKind::Unattended);
}

#[test]
fn an_answer_with_no_text_or_too_much_is_refused_and_the_turn_stays_open() {
	let mut plug = connected();
	plug.prompt(1, "go");
	let empty = sent(&mut plug, 1, json!({"verb":"answer","id":"k.1","text":" \n"}));
	assert!(empty.events.is_empty());
	assert_eq!(result(&empty), json!({"request": 1, "outcome": {"invalid": NO_ANSWER}}));
	assert!(NO_ANSWER.contains(crate::bot::reply::NO_REPLY));
	let long = json!({"verb": "step", "id": "k.1", "title": "t", "text": "x".repeat(MAX_TEXT_BYTES + 1)});
	let long = sent(&mut plug, 2, long);
	assert!(long.events.is_empty());
	assert_eq!(result(&long), json!({"request": 2, "outcome": {"invalid": TOO_LONG}}));
	let answer = sent(&mut plug, 3, json!({"verb":"answer","id":"k.1","text":"done"}));
	assert_eq!(answer.events.last(), Some(&Event::Idle(Stop::EndTurn)));
}

#[test]
fn a_numbered_command_the_plug_cannot_read_is_refused_and_changes_nothing() {
	let mut plug = connected();
	plug.prompt(1, "go");
	let out = plug.read(r#"{"request":5,"command":{"verb":"answer","text":"x"}}"#);
	assert!(out.events.is_empty());
	assert_eq!(result(&out), json!({"request": 5, "outcome": {"invalid": NO_COMMAND}}));
	for line in [r#"{"request":4,"id":"k.1"}"#, "not json"] {
		let out = plug.read(line);
		assert!(out.events.is_empty() && out.lines.is_empty(), "{line}");
	}
}

#[test]
fn a_first_line_that_is_no_greeting_fails_the_opening_and_says_to_restart_attend() {
	let mut plug = External::new(full());
	plug.start(&open(None)).unwrap();
	let out = plug.read(r#"{"connected":"k"}"#);
	assert!(
		matches!(&out.events[..], [Event::NotOpened(refusal)] if refusal.message.contains("Restart bot attend")),
		"{:?}",
		out.events
	);
}

#[test]
fn a_thought_shows_as_the_agents_thinking_and_leaves_the_turn_open() {
	let mut plug = connected();
	plug.prompt(1, "why is the gate red?");
	let out = sent(
		&mut plug,
		1,
		json!({"verb":"thought","id":"k.1","text":"The log names one test."}),
	);
	assert_eq!(result(&out), json!({"request": 1, "outcome": "taken"}));
	let [Event::Update(update)] = &out.events[..] else {
		panic!("expected one update, got {:?}", out.events)
	};
	assert_eq!(update["sessionUpdate"], "agent_thought_chunk");
	assert_eq!(update["content"]["text"], "The log names one test.");
	let empty = sent(&mut plug, 2, json!({"verb":"thought","id":"k.1","text":" "}));
	assert_eq!(result(&empty)["outcome"]["invalid"], "a thought needs --text");
	let answered = sent(&mut plug, 3, json!({"verb":"answer","id":"k.1","text":"one test"}));
	assert_eq!(result(&answered)["outcome"], "taken");
}

#[test]
fn a_failure_ends_only_a_turn_the_agent_began() {
	let mut plug = connected();
	let fail = |plug: &mut External, text: &str| sent(plug, 9, json!({"verb": "fail", "text": text}));
	let idle = fail(&mut plug, "");
	assert_eq!(result(&idle), json!({"request": 9, "outcome": "over"}));
	assert!(idle.events.is_empty());

	// The agent has not begun this turn, so a failure leaves it open.
	plug.prompt(1, "ping");
	let unread = fail(&mut plug, "");
	assert_eq!(result(&unread), json!({"request": 9, "outcome": "over"}));
	assert!(unread.events.is_empty());

	sent(&mut plug, 1, json!({"verb":"thought","id":"k.1","text":"reading"}));
	let out = fail(&mut plug, "");
	assert_eq!(result(&out), json!({"request": 9, "outcome": "taken", "ended": true}));
	assert_eq!(
		out.events,
		[Event::Idle(Stop::Failed(Refusal::new(
			rpc::INTERNAL_ERROR,
			STOPPED_SHORT
		)))]
	);
	let late = sent(&mut plug, 3, json!({"verb":"answer","id":"k.1","text":"pong"}));
	assert_eq!(result(&late), json!({"request": 3, "outcome": "over"}));

	// The bot asks again in a turn the agent has yet to begin.
	plug.prompt(2, "ping");
	assert_eq!(result(&fail(&mut plug, ""))["outcome"], "over");
	sent(&mut plug, 4, json!({"verb":"step","id":"k.2","title":"look"}));
	let out = fail(&mut plug, "the model refused the request");
	let [Event::Idle(Stop::Failed(refusal))] = &out.events[..] else {
		panic!("expected a failed stop, got {:?}", out.events)
	};
	assert_eq!(refusal.message, "the model refused the request");
}

#[test]
fn a_failure_ends_a_follow_up_with_the_turn_it_joined_and_an_unbegun_turn_when_told_to() {
	let mut plug = connected();
	plug.prompt(1, "go");
	sent(&mut plug, 1, json!({"verb":"thought","id":"k.1","text":"reading"}));
	plug.prompt(2, "and this");
	let out = sent(&mut plug, 2, json!({"verb":"fail"}));
	assert_eq!(result(&out)["outcome"], "taken");
	let late = sent(&mut plug, 3, json!({"verb":"answer","id":"k.2","text":"both"}));
	assert_eq!(result(&late), json!({"request": 3, "outcome": "over"}));

	// An agent that stopped on an error may have stopped as it read this.
	plug.prompt(3, "go");
	let out = sent(&mut plug, 4, json!({"verb":"fail","unbegun":true}));
	assert_eq!(result(&out), json!({"request": 4, "outcome": "taken", "ended": true}));
	assert_eq!(
		result(&sent(&mut plug, 5, json!({"verb":"fail","unbegun":true})))["outcome"],
		"over"
	);
}

#[test]
fn a_failed_prompt_cannot_take_a_newer_follow_up() {
	let mut plug = connected();
	plug.prompt(1, "go");
	plug.prompt(2, "also this");
	let fail = |id| json!({"verb":"failprompt", "id":id, "text":""});
	assert_eq!(result(&sent(&mut plug, 1, fail("k.1")))["outcome"], "over");
	assert_eq!(result(&sent(&mut plug, 2, fail("k.2")))["ended"], true);
	assert_eq!(result(&sent(&mut plug, 3, fail("k.2")))["outcome"], "over");
}

#[test]
fn an_agent_reports_each_kind_the_refusal_names() {
	assert_eq!(
		no_kind(),
		"--kind takes sign-in, usage-limit, declined, outage, or crash"
	);
	let mut plug = connected();
	for kind in FailureKind::ALL {
		let name = kind.as_str();
		plug.prompt(1, "go");
		let out = sent(&mut plug, 1, json!({"verb": "fail", "unbegun": true, "kind": name}));
		if !reportable(kind) {
			// The bot finds this one itself, and the refusal leaves the turn open.
			assert_eq!(result(&out)["outcome"]["invalid"], no_kind(), "{name}");
			assert!(out.events.is_empty(), "{name}");
			plug.cancel();
			continue;
		}
		let [Event::Idle(Stop::Failed(refusal))] = &out.events[..] else {
			panic!("expected a failed turn for {name}, got {:?}", out.events)
		};
		assert_eq!(refusal_kind(refusal), kind);
	}
	assert!(!reportable(FailureKind::Unattended) && !reportable(FailureKind::UnsupportedSessionScope));
}

#[test]
fn the_guide_says_which_reported_kinds_the_bot_tries_again() {
	let guide = include_str!("../../../../../../../../../docs/rooms/external-agent.md");
	for (kind, ..) in REPORTABLE {
		let name = kind.as_str();
		let row = guide
			.lines()
			.find(|row| row.starts_with(&format!("| `{name}`")))
			.unwrap_or_else(|| panic!("the guide has no row for `{name}`"));
		assert_eq!(!row.contains("at once"), kind.retryable(), "{row}");
	}
}
