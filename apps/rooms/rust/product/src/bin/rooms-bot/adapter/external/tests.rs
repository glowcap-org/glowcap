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
	plug.read(r#"{"connected":"k"}"#);
	plug
}

fn shown(out: &Out) -> Value {
	let line: Value = serde_json::from_str(&out.lines[0]).unwrap();
	line["show"].clone()
}

fn result(out: &Out) -> Value {
	let line: Value = serde_json::from_str(out.lines.last().unwrap()).unwrap();
	line["result"].clone()
}

#[test]
fn the_socket_is_beside_the_sessions() {
	let start = External::new(full()).start(&open(None)).unwrap();
	let Endpoint::Socket { path, .. } = start else {
		panic!("expected a socket")
	};
	assert_eq!(path, Path::new("/w/bot/harness/external/agent.sock"));
	assert_eq!(
		socket_of(Path::new("/w/bot")),
		Path::new("/w/bot/harness/external/agent.sock")
	);
}

#[test]
fn a_safe_run_a_bare_agent_and_a_check_in_are_refused_before_anything_starts() {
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
	let check_in = Options {
		check_in: true,
		..full()
	};
	assert_eq!(
		External::new(check_in).start(&open(None)).unwrap_err().message,
		NO_CHECK_IN
	);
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
	assert_eq!(new.read(r#"{"connected":"k"}"#).events, opened("k"));
	let mut resumed = External::new(full());
	resumed.start(&open(Some("earlier"))).unwrap();
	assert_eq!(resumed.read(r#"{"connected":"k2"}"#).events, opened("earlier"));
}

#[test]
fn a_prompt_starts_a_turn_and_a_second_one_joins_it() {
	let mut plug = connected();
	let first = plug.prompt(7, "hello");
	assert_eq!(first.events, [Event::Taken(7)]);
	assert_eq!(
		shown(&first),
		json!({"kind": "prompt", "id": "k.1", "text": "hello", "joins": false, "instructions": "be brief"})
	);
	let second = plug.prompt(8, "and this");
	assert_eq!(
		shown(&second),
		json!({"kind": "prompt", "id": "k.2", "text": "and this", "joins": true})
	);
}

#[test]
fn an_answer_that_predates_a_follow_up_is_refused_and_the_turn_stays_open() {
	let mut plug = connected();
	plug.prompt(1, "go");
	plug.prompt(2, "and this");
	let early = plug.read(r#"{"verb":"answer","request":1,"id":"k.1","text":"done"}"#);
	assert!(early.events.is_empty());
	assert_eq!(result(&early)["invalid"], JOINED);
	let step = plug.read(r#"{"verb":"step","request":2,"id":"k.1","title":"t","text":""}"#);
	assert_eq!(result(&step), json!({"request": 2, "taken": true}));
	let answer = plug.read(r#"{"verb":"answer","request":3,"id":"k.2","text":"both"}"#);
	assert_eq!(answer.events.last(), Some(&Event::Idle(Stop::EndTurn)));
	let other = plug.read(r#"{"verb":"answer","request":4,"id":"j.2","text":"x"}"#);
	assert_eq!(result(&other), json!({"request": 4, "over": true}));
}

#[test]
fn a_session_takes_one_key_and_a_title_counts_toward_the_text_limit() {
	let mut plug = connected();
	plug.prompt(1, "go");
	let rekey = plug.read(r#"{"connected":"other","verb":"answer","request":1,"id":"other.1","text":"x"}"#);
	assert_eq!(result(&rekey), json!({"request": 1, "over": true}));
	let long = json!({"verb": "step", "request": 2, "id": "k.1", "title": "t".repeat(MAX_TEXT_BYTES), "text": "x"});
	assert_eq!(result(&plug.read(&long.to_string()))["invalid"], TOO_LONG);
}

#[test]
fn a_step_shows_on_the_turn_and_an_answer_ends_it() {
	let mut plug = connected();
	plug.prompt(1, "go");
	let step = plug.read(r#"{"verb":"step","request":4,"id":"k.1","title":"read the plan","text":"three parts"}"#);
	assert_eq!(result(&step), json!({"request": 4, "taken": true}));
	assert_eq!(step.events.len(), 1);
	let answer = plug.read(r#"{"verb":"answer","request":5,"id":"k.1","text":"done"}"#);
	assert_eq!(result(&answer), json!({"request": 5, "taken": true, "ended": true}));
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
	let late = plug.read(r#"{"verb":"answer","request":9,"id":"k.1","text":"late"}"#);
	assert!(late.events.is_empty());
	assert_eq!(result(&late), json!({"request": 9, "over": true}));
	plug.prompt(2, "next");
	let stale = plug.read(r#"{"verb":"answer","request":10,"id":"k.1","text":"late"}"#);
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
	let empty = plug.read(r#"{"verb":"answer","request":1,"id":"k.1","text":" \n"}"#);
	assert!(empty.events.is_empty());
	assert_eq!(result(&empty), json!({"request": 1, "invalid": NO_ANSWER}));
	assert!(NO_ANSWER.contains(crate::bot::reply::NO_REPLY));
	let long = json!({"verb": "step", "request": 2, "id": "k.1", "title": "t", "text": "x".repeat(MAX_TEXT_BYTES + 1)});
	let long = plug.read(&long.to_string());
	assert!(long.events.is_empty());
	assert_eq!(result(&long), json!({"request": 2, "invalid": TOO_LONG}));
	let answer = plug.read(r#"{"verb":"answer","request":3,"id":"k.1","text":"done"}"#);
	assert_eq!(answer.events.last(), Some(&Event::Idle(Stop::EndTurn)));
}

#[test]
fn a_line_with_no_verb_or_no_turn_id_is_refused() {
	let mut plug = connected();
	plug.prompt(1, "go");
	let other = plug.read(r#"{"request":4,"id":"k.1"}"#);
	assert!(other.events.is_empty());
	assert_eq!(result(&other)["request"], 4);
	assert!(result(&other)["invalid"].is_string());
	for verb in [Verb::Step, Verb::Thought, Verb::Answer] {
		let unnamed = plug.read(&json!({"request": 5, "verb": verb.name(), "title": "t", "text": "x"}).to_string());
		assert_eq!(
			result(&unnamed),
			json!({"request": 5, "invalid": NO_COMMAND}),
			"{verb:?}"
		);
	}
	assert_eq!(Verb::named("fail"), Some(Verb::Fail));
	assert_eq!(Verb::named("attend"), None);
}

#[test]
fn a_thought_shows_as_the_agents_thinking_and_leaves_the_turn_open() {
	let mut plug = connected();
	plug.prompt(1, "why is the gate red?");
	let out = plug.read(r#"{"request":1,"verb":"thought","id":"k.1","text":"The log names one test."}"#);
	assert_eq!(result(&out), json!({"request": 1, "taken": true}));
	let [Event::Update(update)] = &out.events[..] else {
		panic!("expected one update, got {:?}", out.events)
	};
	assert_eq!(update["sessionUpdate"], "agent_thought_chunk");
	assert_eq!(update["content"]["text"], "The log names one test.");
	let empty = plug.read(r#"{"request":2,"verb":"thought","id":"k.1","text":" "}"#);
	assert_eq!(result(&empty)["invalid"], "a thought needs text");
	let answered = plug.read(r#"{"request":3,"verb":"answer","id":"k.1","text":"one test"}"#);
	assert_eq!(result(&answered)["taken"], true);
}

#[test]
fn a_failure_ends_only_a_turn_the_agent_began() {
	let mut plug = connected();
	let fail =
		|plug: &mut External, text: &str| plug.read(&json!({"request": 9, "verb": "fail", "text": text}).to_string());
	let idle = fail(&mut plug, "");
	assert_eq!(result(&idle), json!({"request": 9, "over": true}));
	assert!(idle.events.is_empty());

	// The agent has not begun this turn, so a failure leaves it open.
	plug.prompt(1, "ping");
	let unread = fail(&mut plug, "");
	assert_eq!(result(&unread), json!({"request": 9, "over": true}));
	assert!(unread.events.is_empty());

	plug.read(r#"{"request":1,"verb":"thought","id":"k.1","text":"reading"}"#);
	let out = fail(&mut plug, "");
	assert_eq!(result(&out), json!({"request": 9, "taken": true, "ended": true}));
	assert_eq!(
		out.events,
		[Event::Idle(Stop::Failed(Refusal::new(
			rpc::INTERNAL_ERROR,
			STOPPED_SHORT
		)))]
	);
	let late = plug.read(r#"{"request":3,"verb":"answer","id":"k.1","text":"pong"}"#);
	assert_eq!(result(&late), json!({"request": 3, "over": true}));

	// The bot asks again in a turn the agent has yet to begin.
	plug.prompt(2, "ping");
	assert_eq!(result(&fail(&mut plug, ""))["over"], true);
	plug.read(r#"{"request":4,"verb":"step","id":"k.2","title":"look"}"#);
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
	plug.read(r#"{"request":1,"verb":"thought","id":"k.1","text":"reading"}"#);
	plug.prompt(2, "and this");
	let out = plug.read(r#"{"request":2,"verb":"fail"}"#);
	assert_eq!(result(&out)["taken"], true);
	let late = plug.read(r#"{"request":3,"verb":"answer","id":"k.2","text":"both"}"#);
	assert_eq!(result(&late), json!({"request": 3, "over": true}));

	// An agent that stopped on an error may have stopped as it read this.
	plug.prompt(3, "go");
	let out = plug.read(r#"{"request":4,"verb":"fail","unbegun":true}"#);
	assert_eq!(result(&out), json!({"request": 4, "taken": true, "ended": true}));
	assert_eq!(
		result(&plug.read(r#"{"request":5,"verb":"fail","unbegun":true}"#))["over"],
		true
	);
}

#[test]
fn an_agent_reports_each_kind_the_refusal_names() {
	assert_eq!(
		no_kind(),
		"--kind takes sign-in, usage-limit, declined, outage, or crash"
	);
	let mut plug = connected();
	for (request, kind) in FailureKind::ALL.into_iter().enumerate() {
		let name = serde_json::to_value(kind).unwrap();
		plug.prompt(request as u64 + 1, "go");
		let line = json!({"request": request, "verb": "fail", "unbegun": true, "kind": name});
		let out = plug.read(&line.to_string());
		if !reportable(kind) {
			// The bot finds this one itself, and the refusal leaves the turn open.
			assert_eq!(result(&out)["invalid"], no_kind(), "{name}");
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
