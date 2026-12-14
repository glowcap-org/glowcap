//! The ACP plug against scripted lines of a published adapter: the
//! handshake and what it refuses, how prompts tie to their echoes, and how
//! state, updates, requests, and the session's end pass on.
use super::*;
use crate::bot::harness::Scanner;
use std::path::PathBuf;

const SESSION: &str = "s-1";

/// Each pinned adapter's answer to `initialize`, recorded offline.
const RECORDED: [(&str, &str); 2] = [
	(
		"claude-agent-acp",
		include_str!("../../../../../tests/bot_harness/acp/claude-agent-acp-0.113.0.initialize.jsonl"),
	),
	(
		"codex-acp",
		include_str!("../../../../../tests/bot_harness/acp/codex-acp-2.12.1.initialize.jsonl"),
	),
];

fn plug() -> Published {
	Published::new("claude-agent-acp", Permission::Full, Extensions::Installed)
}

fn open(resume: Option<&str>, servers: Value) -> Open {
	Open {
		cwd: PathBuf::from("/w"),
		system: Some("be brief".into()),
		resume: resume.map(str::to_owned),
		servers,
		client: json!({"elicitation": {"form": {}}}),
	}
}

fn parsed(lines: &[String]) -> Vec<Value> {
	lines.iter().map(|line| serde_json::from_str(line).unwrap()).collect()
}

fn read(plug: &mut Published, line: Value) -> Out {
	plug.read(&line.to_string())
}

fn answer(id: u64, result: Value) -> Value {
	json!({"jsonrpc": "2.0", "id": id, "result": result})
}

fn refusal(id: u64, code: i64, message: &str) -> Value {
	json!({"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": message}})
}

fn update(session: &str, update: Value) -> Value {
	json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": session, "update": update}})
}

fn echo(message: &str) -> Value {
	update(
		SESSION,
		json!({"sessionUpdate": "user_message", "messageId": message, "content": [{"type": "text", "text": "x"}]}),
	)
}

fn state(state: &str) -> Value {
	update(SESSION, json!({"sessionUpdate": "state_update", "state": state}))
}

/// An `initialize` answer that offers sessions with `session` among their
/// capabilities.
fn initialized(session: Value) -> Value {
	json!({"protocolVersion": 2, "capabilities": {"session": session}})
}

fn offering() -> Value {
	initialized(json!({"systemPrompt": {}, "mcp": {"stdio": {}}, "prompt": {"delivery": {"steer": {}}}}))
}

/// A plug whose adapter answered `initialize` with `initialized` and opened
/// the session, and what it wrote for the session request.
fn opened_with(initialized: Value) -> (Published, Value) {
	let mut plug = plug();
	plug.start(&open(None, json!([]))).unwrap();
	let lines = parsed(&read(&mut plug, answer(0, initialized)).lines);
	let events = read(&mut plug, answer(1, json!({"sessionId": SESSION}))).events;
	assert_eq!(
		events,
		[Event::Opened {
			session: SESSION.into(),
			options: Value::Null
		}]
	);
	(plug, lines[0].clone())
}

fn opened() -> Published {
	opened_with(offering()).0
}

/// The plug starts the adapter with its own `initialize`, which carries the
/// client's capabilities, and opens the session with the instructions and
/// servers once the adapter offers them.
#[test]
fn the_plug_initializes_then_opens_the_session() {
	let mut plug = plug();
	let servers = json!([{"name": "rooms", "command": "/bin/rooms", "args": [], "env": []}]);
	let start = plug.start(&open(None, servers.clone())).unwrap();
	assert_eq!(start.program, "claude-agent-acp");
	assert!(start.args.is_empty());
	assert_eq!(start.cwd, PathBuf::from("/w"));
	let initialize = &parsed(&start.lines)[0];
	assert_eq!(initialize["method"], "initialize");
	assert_eq!(initialize["params"]["protocolVersion"], 2);
	assert_eq!(
		initialize["params"]["capabilities"],
		json!({"elicitation": {"form": {}}})
	);
	let opening = parsed(&read(&mut plug, answer(0, offering())).lines);
	assert_eq!(opening[0]["method"], "session/new");
	assert_eq!(
		opening[0]["params"],
		json!({"cwd": "/w", "mcpServers": servers, "systemPrompt": handshake::system_prompt("be brief")})
	);
	let opened = read(&mut plug, answer(1, json!({"sessionId": SESSION, "configOptions": []})));
	assert_eq!(
		opened.events,
		[Event::Opened {
			session: SESSION.into(),
			options: json!([])
		}]
	);
}

/// A resume names its session, and an answer that names none keeps it. A
/// missing session is refused as the adapter refused it.
#[test]
fn a_resume_continues_the_session_asked_for() {
	let mut plug = plug();
	plug.start(&open(Some(SESSION), json!([]))).unwrap();
	let opening = parsed(&read(&mut plug, answer(0, offering())).lines);
	assert_eq!(opening[0]["method"], "session/resume");
	assert_eq!(opening[0]["params"]["sessionId"], SESSION);
	let early = read(&mut plug, state("idle"));
	assert_eq!(
		early.events,
		[Event::State(json!({"sessionUpdate": "state_update", "state": "idle"}))]
	);
	let opened = read(&mut plug, answer(1, json!({})));
	assert_eq!(
		opened.events,
		[Event::Opened {
			session: SESSION.into(),
			options: Value::Null
		}]
	);

	let mut plug = self::plug();
	plug.start(&open(Some("gone"), json!([]))).unwrap();
	read(&mut plug, answer(0, offering()));
	let missing = read(&mut plug, refusal(1, rpc::RESOURCE_NOT_FOUND, "no such session"));
	assert_eq!(
		missing.events,
		[Event::NotOpened(Refusal::new(
			rpc::RESOURCE_NOT_FOUND,
			"no such session"
		))]
	);
}

/// The session does not open on an adapter that speaks another version,
/// offers no sessions, takes no instructions, or starts no MCP servers it
/// is given, nor when its answer names no session.
#[test]
fn an_adapter_that_cannot_hold_the_session_is_refused() {
	let refused = |line: Value, servers: Value| {
		let mut plug = plug();
		plug.start(&open(None, servers)).unwrap();
		let out = read(&mut plug, line);
		assert!(out.lines.is_empty(), "{out:?}");
		match &out.events[..] {
			[Event::NotOpened(refusal)] => refusal.clone(),
			other => panic!("{other:?}"),
		}
	};
	let old = refused(
		answer(0, json!({"protocolVersion": 1, "capabilities": {"session": {}}})),
		json!([]),
	);
	assert_eq!(old.code, rpc::UNSUPPORTED_VERSION);
	assert_eq!(
		old.message,
		"the adapter speaks ACP version 1, and the bot speaks version 2"
	);
	assert_eq!(
		refused(answer(0, json!({"protocolVersion": 2, "capabilities": {}})), json!([])),
		Refusal::new(rpc::INVALID_PARAMS, handshake::NO_SESSIONS)
	);
	assert_eq!(
		refused(answer(0, initialized(json!({"mcp": {"stdio": {}}}))), json!([])),
		Refusal::new(rpc::INVALID_PARAMS, handshake::NO_SYSTEM_PROMPT)
	);
	assert_eq!(
		refused(
			answer(0, initialized(json!({"systemPrompt": {}}))),
			json!([{"name": "rooms"}])
		),
		Refusal::new(rpc::INVALID_PARAMS, NO_SERVERS)
	);
	assert_eq!(
		refused(refusal(0, rpc::AUTH_REQUIRED, "sign in"), json!([])),
		Refusal::new(rpc::AUTH_REQUIRED, "sign in"),
		"the adapter's own refusal"
	);

	let mut plug = plug();
	plug.start(&open(None, json!([]))).unwrap();
	read(&mut plug, answer(0, offering()));
	let nameless = read(&mut plug, answer(1, json!({})));
	assert_eq!(
		nameless.events,
		[Event::NotOpened(Refusal::new(
			rpc::INTERNAL_ERROR,
			handshake::NO_SESSION_ID
		))]
	);
}

/// A safe run and a run that loads nothing installed are refused before the
/// adapter starts, in the words the harness row uses.
#[test]
fn a_safe_run_and_a_bare_run_are_refused_before_the_adapter_starts() {
	let mut safe = Published::new("claude-agent-acp", Permission::Safe, Extensions::Installed);
	let refused = safe.start(&open(None, json!([]))).unwrap_err();
	assert_eq!(refused.message, acp::unconfined("claude-agent-acp"));
	let mut bare = Published::new("codex-acp", Permission::Full, Extensions::None);
	let refused = bare.start(&open(None, json!([]))).unwrap_err();
	assert_eq!(refused.message, acp::LOADS_INSTALLED);
}

/// Each pinned adapter's recorded answer opens a session with the bot's
/// instructions and the Rooms server. Neither offers prompt delivery, so a
/// prompt while it works goes plain.
#[test]
fn each_pinned_adapter_opens_a_session_with_the_instructions_and_servers() {
	for (program, recorded) in RECORDED {
		let answered: Value = serde_json::from_str(recorded).unwrap_or_else(|error| panic!("{program}: {error}"));
		let mut plug = plug();
		plug.start(&open(None, json!([{"name": "rooms"}]))).unwrap();
		let opening = parsed(&read(&mut plug, answer(0, answered["result"].clone())).lines);
		assert_eq!(opening[0]["method"], "session/new", "{program}");
		assert_eq!(opening[0]["params"]["systemPrompt"]["mode"], "append", "{program}");
		assert_eq!(opening[0]["params"]["mcpServers"][0]["name"], "rooms", "{program}");
		read(&mut plug, answer(1, json!({"sessionId": SESSION})));
		read(&mut plug, state("running"));
		let prompt = parsed(&plug.prompt(1, "also").lines);
		assert_eq!(prompt[0]["params"].get("delivery"), None, "{program}");
	}
}

/// A prompt is one text block. Its answer and its echo, in either order,
/// say the prompt joined the work, and the adapter's echo is dropped.
#[test]
fn a_prompt_is_taken_when_its_echo_and_answer_agree_in_either_order() {
	let mut plug = opened();
	let sent = parsed(&plug.prompt(7, "hello").lines);
	assert_eq!(
		sent[0],
		json!({"jsonrpc": "2.0", "id": 2, "method": "session/prompt",
			"params": {"sessionId": SESSION, "prompt": [{"type": "text", "text": "hello"}]}})
	);
	assert_eq!(read(&mut plug, answer(2, json!({"messageId": "a"}))).events, []);
	assert_eq!(read(&mut plug, echo("a")).events, [Event::Taken(7)]);
	assert_eq!(read(&mut plug, echo("a")).events, [], "a repeated chunk");

	plug.prompt(8, "again");
	assert_eq!(
		read(&mut plug, echo("b")).events,
		[Event::Taken(8)],
		"the one prompt waiting"
	);
	assert_eq!(read(&mut plug, answer(3, json!({"messageId": "b"}))).events, []);

	let theirs = read(&mut plug, echo("c")).events;
	assert!(
		matches!(&theirs[..], [Event::Update(_)]),
		"an echo of no prompt: {theirs:?}"
	);
}

/// An echo that arrives while two prompts wait is held, with what follows
/// it, until an answer names it.
#[test]
fn an_early_echo_while_two_prompts_wait_is_held_until_an_answer_names_it() {
	let mut plug = opened();
	plug.prompt(7, "first");
	plug.prompt(8, "second");
	assert_eq!(read(&mut plug, echo("b")).events, []);
	let chunk =
		json!({"sessionUpdate": "agent_message_chunk", "messageId": "r", "content": {"type": "text", "text": "hi"}});
	assert_eq!(read(&mut plug, update(SESSION, chunk.clone())).events, []);
	assert_eq!(read(&mut plug, answer(2, json!({"messageId": "a"}))).events, []);
	let named = read(&mut plug, answer(3, json!({"messageId": "b"})));
	assert_eq!(named.events, [Event::Taken(8), Event::Update(chunk)]);
	assert_eq!(read(&mut plug, echo("a")).events, [Event::Taken(7)]);
}

/// A refused prompt is refused with the adapter's error.
#[test]
fn a_refused_prompt_carries_the_adapter_error() {
	let mut plug = opened();
	plug.prompt(7, "x");
	let refused = read(&mut plug, refusal(2, rpc::INVALID_PARAMS, "too long"));
	assert_eq!(
		refused.events,
		[Event::Refused(7, Refusal::new(rpc::INVALID_PARAMS, "too long"))]
	);
}

/// A prompt while work is under way steers it where the adapter offers
/// steering, and goes plain where it does not. A state update passes on as
/// written.
#[test]
fn a_prompt_steers_only_where_the_adapter_offers_it() {
	let mut plug = opened();
	let quiet = parsed(&plug.prompt(7, "first").lines);
	assert_eq!(quiet[0]["params"].get("delivery"), None);
	let running = json!({"sessionUpdate": "state_update", "state": "running", "background": {"toolCalls": []}});
	assert_eq!(
		read(&mut plug, update(SESSION, running.clone())).events,
		[Event::State(running)]
	);
	let steered = parsed(&plug.prompt(8, "also").lines);
	assert_eq!(steered[0]["params"]["delivery"], "steer");

	let (mut plain, _) = opened_with(initialized(json!({"systemPrompt": {}})));
	read(&mut plain, state("running"));
	let sent = parsed(&plain.prompt(7, "also").lines);
	assert_eq!(sent[0]["params"].get("delivery"), None);
}

/// Settings changes become the session's settings, an announced child
/// session's updates keep its id, and an update of a session never
/// announced is dropped.
#[test]
fn updates_pass_on_by_the_session_they_name() {
	let mut plug = opened();
	let options = json!([{"id": "model"}]);
	let changed = update(
		SESSION,
		json!({"sessionUpdate": "config_option_update", "configOptions": options}),
	);
	assert_eq!(read(&mut plug, changed).events, [Event::Options(options)]);
	let announced = json!({"sessionUpdate": "subagent_update", "sessionId": "child", "status": "running"});
	assert_eq!(
		read(&mut plug, update(SESSION, announced.clone())).events,
		[Event::Update(announced)]
	);
	let said = json!({"sessionUpdate": "agent_message_chunk", "messageId": "c1"});
	assert_eq!(
		read(&mut plug, update("child", said.clone())).events,
		[Event::ChildUpdate {
			session: "child".into(),
			update: said.clone()
		}]
	);
	assert_eq!(read(&mut plug, update("stranger", said)).events, []);
}

/// A child that a child announces is known as its parent is, so its own
/// updates pass on.
#[test]
fn a_child_of_a_child_is_announced() {
	let mut plug = opened();
	let announce = |child: &str| json!({"sessionUpdate": "subagent_update", "sessionId": child});
	read(&mut plug, update(SESSION, announce("child")));
	assert_eq!(
		read(&mut plug, update("child", announce("grandchild"))).events,
		[Event::ChildUpdate {
			session: "child".into(),
			update: announce("grandchild")
		}]
	);
	let said = json!({"sessionUpdate": "agent_message_chunk", "messageId": "g1"});
	assert_eq!(
		read(&mut plug, update("grandchild", said.clone())).events,
		[Event::ChildUpdate {
			session: "grandchild".into(),
			update: said
		}]
	);
}

/// The plug keeps the newest children the bound allows, so a long session
/// keeps passing on new children, and the oldest one's late update is
/// dropped.
#[test]
fn the_newest_children_are_kept() {
	let mut plug = opened();
	for child in 0..=MAX_SUBAGENTS {
		read(
			&mut plug,
			update(
				SESSION,
				json!({"sessionUpdate": "subagent_update", "sessionId": format!("c{child}")}),
			),
		);
	}
	let said = json!({"sessionUpdate": "agent_message_chunk", "messageId": "m"});
	assert_eq!(read(&mut plug, update("c0", said.clone())).events, [], "the oldest");
	for kept in ["c1".to_owned(), format!("c{MAX_SUBAGENTS}")] {
		let out = read(&mut plug, update(&kept, said.clone()));
		assert_eq!(out.events.len(), 1, "{kept}");
	}
}

/// A request of the adapter, a child's included, is a question for the
/// client under its id. An answer goes back as the result, and a withdrawn
/// one as cancelled.
#[test]
fn a_request_is_a_question_answered_or_withdrawn() {
	let mut plug = opened();
	let params = json!({"sessionId": "child", "title": "Run it?", "options": []});
	let asked = read(
		&mut plug,
		json!({"jsonrpc": "2.0", "id": "p1", "method": "session/request_permission", "params": params}),
	);
	assert_eq!(
		asked.events,
		[Event::Ask {
			key: "\"p1\"".into(),
			method: "session/request_permission".into(),
			params,
		}]
	);
	let outcome = json!({"outcome": {"outcome": "selected", "optionId": "allow"}});
	assert_eq!(
		parsed(&plug.answer("\"p1\"", Some(&outcome)).lines),
		[json!({"jsonrpc": "2.0", "id": "p1", "result": outcome})]
	);
	assert_eq!(plug.answer("\"p1\"", None), Out::default(), "answered once");

	read(
		&mut plug,
		json!({"jsonrpc": "2.0", "id": 9, "method": "elicitation/create", "params": {}}),
	);
	let withdrawn = parsed(&plug.answer("9", None).lines);
	assert_eq!(withdrawn[0]["id"], 9);
	assert_eq!(withdrawn[0]["error"]["code"], rpc::REQUEST_CANCELLED);
}

/// A request whose id another waiting request holds is the adapter's protocol
/// error, refused at once without a question.
#[test]
fn a_reused_request_id_is_refused_as_invalid() {
	let mut plug = opened();
	let ask = json!({"jsonrpc": "2.0", "id": "p1", "method": "elicitation/create", "params": {}});
	read(&mut plug, ask.clone());
	let again = read(&mut plug, ask);
	assert_eq!(again.events, []);
	assert_eq!(parsed(&again.lines)[0]["error"]["code"], rpc::INVALID_REQUEST);
}

/// A request the adapter withdraws leaves the client and is answered as
/// cancelled, and the client's later answer writes nothing. A withdrawal of
/// no waiting request changes nothing.
#[test]
fn a_withdrawn_request_leaves_the_client() {
	let mut plug = opened();
	read(
		&mut plug,
		json!({"jsonrpc": "2.0", "id": 9, "method": "elicitation/create", "params": {}}),
	);
	let cancel = |id: Value| json!({"jsonrpc": "2.0", "method": "$/cancel_request", "params": {"requestId": id}});
	let withdrawn = read(&mut plug, cancel(json!(9)));
	assert_eq!(withdrawn.events, [Event::Withdrawn("9".into())]);
	let answered = parsed(&withdrawn.lines);
	assert_eq!(answered[0]["id"], 9);
	assert_eq!(answered[0]["error"]["code"], rpc::REQUEST_CANCELLED);
	assert_eq!(plug.answer("9", Some(&json!({}))), Out::default());
	assert_eq!(read(&mut plug, cancel(json!(9))), Out::default());
}

/// A setting change settles on the adapter's answer.
#[test]
fn a_setting_change_settles_on_its_answer() {
	let mut plug = opened();
	let sent = parsed(&plug.set(4, "model", &json!("deep")).unwrap().lines);
	assert_eq!(
		sent[0]["params"],
		json!({"sessionId": SESSION, "configId": "model", "type": "id", "value": "deep"})
	);
	let options = json!([{"id": "model", "currentValue": "deep"}]);
	assert_eq!(
		read(&mut plug, answer(2, json!({"configOptions": options}))).events,
		[Event::Settled(4, Ok(options))]
	);
	let toggled = parsed(&plug.set(5, "fast", &json!(true)).unwrap().lines);
	assert_eq!(
		toggled[0]["params"],
		json!({"sessionId": SESSION, "configId": "fast", "type": "boolean", "value": true})
	);
	assert_eq!(
		toggled[0]["params"],
		reported::set_config_option(SESSION, "fast", &json!(true)),
		"the client's own shape"
	);
	assert_eq!(
		read(&mut plug, refusal(3, rpc::INVALID_PARAMS, "no such value")).events,
		[Event::Settled(
			5,
			Err(Refusal::new(rpc::INVALID_PARAMS, "no such value"))
		)]
	);
}

/// A cancel stops the work under way. A close cancels it and closes the
/// session, and on the close's answer the work still under way ends
/// cancelled and each prompt no echo tied is refused as cancelled.
#[test]
fn cancel_and_close_stop_the_work() {
	let mut plug = opened();
	assert_eq!(
		parsed(&plug.cancel().lines),
		[json!({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": SESSION}})]
	);
	read(&mut plug, state("running"));
	plug.prompt(7, "first");
	let closing = parsed(&plug.close().lines);
	assert_eq!(closing[0]["method"], "session/cancel");
	assert_eq!(closing[1]["method"], "session/close");
	let closed = read(&mut plug, answer(closing[1]["id"].as_u64().unwrap(), json!({})));
	assert_eq!(
		closed.events,
		[
			Event::Idle(Stop::Cancelled),
			Event::Refused(7, Refusal::new(rpc::REQUEST_CANCELLED, "the session closed"))
		]
	);
}

/// A refused close ends the session as an answered one does.
#[test]
fn a_refused_close_still_ends_the_work() {
	let mut plug = opened();
	read(&mut plug, state("running"));
	let closing = parsed(&plug.close().lines);
	let id = closing[1]["id"].as_u64().unwrap();
	let closed = read(&mut plug, refusal(id, rpc::INTERNAL_ERROR, "busy"));
	assert_eq!(closed.events, [Event::Idle(Stop::Cancelled)]);
	assert_eq!(plug.prompt(7, "x").events.len(), 1, "no session is open");
}

/// A prompt the echo already tied stays taken when its answer is an error:
/// the work's own state reports how it ended.
#[test]
fn an_error_answer_after_the_echo_changes_nothing() {
	let mut plug = opened();
	plug.prompt(7, "x");
	assert_eq!(read(&mut plug, echo("a")).events, [Event::Taken(7)]);
	assert_eq!(read(&mut plug, refusal(2, rpc::INTERNAL_ERROR, "boom")).events, []);
}

/// An exit is an internal error that says how the adapter ended, and only
/// a notification too long to read lets the session go on.
#[test]
fn an_exit_and_a_skipped_line_end_the_session_unless_nothing_waits_on_them() {
	let mut plug = opened();
	assert_eq!(
		plug.exited(Some(2), "boom"),
		Refusal::new(rpc::INTERNAL_ERROR, lines::exit_detail(Some(2), "boom"))
	);
	let skipped = |line: Value| {
		let mut scanner = Scanner::default();
		scanner.feed(line.to_string().as_bytes());
		scanner.finish()
	};
	let notice = skipped(update(SESSION, json!({"sessionUpdate": "notice"})));
	assert_eq!(plug.skipped(&notice), Some(Out::default()));
	plug.prompt(7, "x");
	assert_eq!(plug.skipped(&skipped(answer(2, json!({"messageId": "a"})))), None);
}
