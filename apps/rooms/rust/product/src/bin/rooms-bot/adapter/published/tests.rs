//! The relay of a published adapter against scripted lines once its
//! session is open: how prompts tie to their echoes, and how state,
//! updates, requests, and the session's end pass on.
use super::*;
use crate::bot::adapter::io::through_a_late_reader;
use crate::bot::harness::{Prepare, Scanner, acp::bounds::MAX_HELD_LINES};
use std::path::PathBuf;

const SESSION: &str = "s-1";

/// The mode the scripted adapter is asked for.
const ASKED: &str = "bypassPermissions";

/// What the relay runs: Claude Code's adapter in the mode it is asked for,
/// with the session's servers.
fn launch() -> Launch {
	Launch {
		program: "claude-agent-acp",
		env: vec![("BASH_DEFAULT_TIMEOUT_MS".into(), "1000".into())],
		prepare: vec![Prepare::Dir("/s".into())],
		mode: ASKED,
		withheld: UPDATE_THE_ADAPTER,
		meta: None,
		servers: true,
		forms: None,
		failures: None,
		confined: false,
	}
}

fn plug() -> Published {
	Published::new(Ok(launch()))
}

/// The permission mode as the adapter reports it, current in `current`.
fn mode(current: &str) -> Value {
	json!({"configId": "mode", "name": "Mode", "type": "select", "currentValue": current,
		"options": [{"value": "default", "name": "Default"}, {"value": ASKED, "name": "Bypass"}]})
}

/// A setting the relay hands on, current in `current`.
fn model(current: &str) -> Value {
	json!({"configId": "model", "name": "Model", "type": "select", "currentValue": current,
		"options": [{"value": "fast", "name": "Fast"}, {"value": "deep", "name": "Deep"}]})
}

/// The session's settings as the adapter reports them, in mode `current`.
fn modes(current: &str) -> Value {
	json!([mode(current), model("fast")])
}

/// The session's settings as the relay hands them on: all but the mode.
fn handed_on() -> Value {
	json!([model("fast")])
}

/// The adapter's answer that opened session `SESSION` in the mode asked.
fn session() -> Value {
	json!({"sessionId": SESSION, "configOptions": modes(ASKED)})
}

fn open(resume: Option<&str>, servers: Value) -> Open {
	Open {
		cwd: PathBuf::from("/w"),
		system: Some(System {
			text: "be brief".into(),
			mode: SystemMode::Append,
		}),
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
	launched(launch(), initialized)
}

/// A relay of `launch` opened as [`opened_with`] opens one.
fn launched(launch: Launch, initialized: Value) -> (Published, Value) {
	let mut plug = Published::new(Ok(launch));
	plug.start(&open(None, json!([]))).unwrap();
	let lines = parsed(&read(&mut plug, answer(0, initialized)).lines);
	let events = read(&mut plug, answer(1, session())).events;
	assert_eq!(
		events,
		[Event::Opened {
			session: SESSION.into(),
			options: handed_on(),
			commands: None,
		}]
	);
	(plug, lines[0].clone())
}

fn opened() -> Published {
	opened_with(offering()).0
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
/// it, until an answer names it. What the work writes waits on for the echo
/// of the prompt that started it.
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
	assert_eq!(named.events, [Event::Taken(8)]);
	assert_eq!(
		read(&mut plug, echo("a")).events,
		[Event::Taken(7), Event::Update(chunk)]
	);
}

/// What the adapter writes between a prompt that starts work and its echo
/// passes on after the prompt is taken, in the order written and ahead of
/// the reply. A prompt sent as the held state shows the work running still
/// steers it, and a notice with no prompt waiting passes on at once.
#[test]
fn what_comes_before_the_echo_of_a_prompt_that_starts_work_follows_it() {
	let mut plug = opened();
	let notice = json!({"sessionUpdate": "notice", "severity": "warning", "title": "Model metadata not found"});
	assert_eq!(
		read(&mut plug, update(SESSION, notice.clone())).events,
		[Event::Update(notice.clone())],
		"no prompt waits"
	);
	plug.prompt(7, "hello");
	let running = json!({"sessionUpdate": "state_update", "state": "running"});
	for written in [notice.clone(), running.clone()] {
		assert_eq!(read(&mut plug, update(SESSION, written)).events, []);
	}
	let steered = parsed(&plug.prompt(8, "also").lines);
	assert_eq!(steered[0]["params"]["delivery"], "steer");
	assert_eq!(read(&mut plug, answer(2, json!({"messageId": "a"}))).events, []);
	assert_eq!(
		read(&mut plug, echo("a")).events,
		[Event::Taken(7), Event::Update(notice.clone()), Event::State(running)]
	);
	let reply =
		json!({"sessionUpdate": "agent_message_chunk", "messageId": "r", "content": {"type": "text", "text": "hi"}});
	assert_eq!(
		read(&mut plug, update(SESSION, reply.clone())).events,
		[Event::Update(reply)]
	);
	assert_eq!(
		read(&mut plug, update(SESSION, notice.clone())).events,
		[Event::Update(notice)],
		"a steer's own echo holds nothing back from the work under way"
	);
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
	read(&mut plug, echo("a"));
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

/// Settings changes become the session's settings without the mode, an
/// announced child session's updates keep its id, and an update of a
/// session never announced is dropped.
#[test]
fn updates_pass_on_by_the_session_they_name() {
	let mut plug = opened();
	let changed = update(
		SESSION,
		json!({"sessionUpdate": "config_option_update", "configOptions": [mode("default"), model("deep")]}),
	);
	assert_eq!(
		read(&mut plug, changed).events,
		[Event::Options(json!([model("deep")]))]
	);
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
/// one as cancelled in the form its method takes.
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
	assert_eq!(
		withdrawn,
		[json!({"jsonrpc": "2.0", "id": 9, "result": {"action": "cancel"}})]
	);
}

/// The agent's module adds what it knows to a form on its way to the
/// client, and to nothing else the adapter asks.
#[test]
fn a_form_carries_what_the_agent_module_adds() {
	fn marked(params: &mut Value) {
		params["marked"] = json!(true);
	}
	let launch = Launch {
		forms: Some(marked),
		..launch()
	};
	let mut plug = launched(launch, offering()).0;
	let request = |id: u64, method: &str| json!({"jsonrpc": "2.0", "id": id, "method": method, "params": {}});
	let asked = |out: Out| match out.events.as_slice() {
		[Event::Ask { params, .. }] => params.clone(),
		other => panic!("not one question: {other:?}"),
	};
	let form = read(&mut plug, request(1, "elicitation/create"));
	assert_eq!(asked(form), json!({"marked": true}));
	let permission = read(&mut plug, request(2, "session/request_permission"));
	assert_eq!(asked(permission), json!({}));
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
/// cancelled, a permission request with the `cancelled` outcome, and the
/// client's later answer writes nothing. A withdrawal of no waiting request
/// changes nothing.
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
	assert_eq!(
		parsed(&withdrawn.lines),
		[json!({"jsonrpc": "2.0", "id": 9, "result": {"action": "cancel"}})]
	);
	assert_eq!(plug.answer("9", Some(&json!({}))), Out::default());
	assert_eq!(read(&mut plug, cancel(json!(9))), Out::default());
	read(
		&mut plug,
		json!({"jsonrpc": "2.0", "id": 10, "method": "session/request_permission", "params": {}}),
	);
	assert_eq!(
		parsed(&read(&mut plug, cancel(json!(10))).lines),
		[json!({"jsonrpc": "2.0", "id": 10, "result": {"outcome": {"outcome": "cancelled"}}})]
	);
}

/// A setting change settles on the adapter's answer, whose settings pass
/// on without the mode.
#[test]
fn a_setting_change_settles_on_its_answer() {
	let mut plug = opened();
	let sent = parsed(&plug.set(4, "model", &json!("deep")).unwrap().lines);
	assert_eq!(
		sent[0]["params"],
		json!({"sessionId": SESSION, "configId": "model", "type": "id", "value": "deep"})
	);
	let options = json!([mode(ASKED), model("deep")]);
	assert_eq!(
		read(&mut plug, answer(2, json!({"configOptions": options}))).events,
		[Event::Settled(4, Ok(json!([model("deep")])))]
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

/// The permission mode is the launch's: a change to it is refused with who
/// sets it, and nothing reaches the adapter.
#[test]
fn the_permission_mode_cannot_be_set_from_the_session() {
	let mut plug = opened();
	for value in [json!("default"), json!(ASKED)] {
		assert_eq!(
			plug.set(4, "mode", &value),
			Err(Refusal::new(rpc::INVALID_PARAMS, MODE_IS_THE_OPERATORS))
		);
	}
	let next = parsed(&plug.prompt(7, "x").lines);
	assert_eq!(next[0]["id"], 2, "no request was written for the mode");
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

/// An exit is an internal error that says how the adapter ended. A
/// notification too long to read lets the session go on, and so does a
/// request, which is refused by its id. A response too long to read ends the
/// session, because the request it answers can never settle.
#[test]
fn an_exit_and_a_skipped_response_end_the_session() {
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
	let request = json!({"jsonrpc": "2.0", "id": "p1", "method": "session/request_permission",
		"params": {"sessionId": SESSION, "options": []}});
	let refused = plug.skipped(&skipped(request)).expect("the session goes on");
	assert_eq!(refused.events, []);
	assert_eq!(
		parsed(&refused.lines),
		[json!({"jsonrpc": "2.0", "id": "p1",
			"error": {"code": rpc::INVALID_REQUEST, "message": rpc::TOO_LONG_REQUEST}})]
	);
	plug.prompt(7, "x");
	assert_eq!(plug.skipped(&skipped(answer(2, json!({"messageId": "a"})))), None);
}

/// Past the bound on what an echo holds, every prompt that waits fails, a
/// request of the adapter's that the hold dropped is refused by its id so
/// the adapter does not wait on it, and the work under way is cancelled.
#[test]
fn a_request_the_hold_drops_is_refused() {
	let mut plug = opened();
	plug.prompt(7, "first");
	plug.prompt(8, "second");
	assert_eq!(read(&mut plug, echo("b")), Out::default());
	let permission = json!({"jsonrpc": "2.0", "id": "p1", "method": "session/request_permission",
		"params": {"sessionId": SESSION, "toolCall": {"toolCallId": "t1"}, "options": []}});
	assert_eq!(read(&mut plug, permission), Out::default(), "held behind the echo");
	let chunk = update(
		SESSION,
		json!({"sessionUpdate": "agent_message_chunk", "messageId": "r", "content": {"type": "text", "text": "hi"}}),
	);
	let dropped = std::iter::repeat_with(|| read(&mut plug, chunk.clone()))
		.take(8192)
		.find(|out| *out != Out::default())
		.expect("the hold has a bound");
	let too_many = crate::bot::harness::acp::bounds::TOO_MANY_HELD;
	let refusal = Refusal::new(rpc::INTERNAL_ERROR, too_many);
	assert_eq!(
		dropped.events,
		[Event::Refused(7, refusal.clone()), Event::Refused(8, refusal)]
	);
	assert_eq!(
		parsed(&dropped.lines),
		[
			json!({"jsonrpc": "2.0", "id": "p1", "error": {"code": rpc::INTERNAL_ERROR, "message": too_many}}),
			json!({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": SESSION}}),
		]
	);
	assert_eq!(
		plug.answer("\"p1\"", None),
		Out::default(),
		"the client was never asked"
	);
}

/// When the adapter writes past what the relay holds behind an echo, each
/// of its requests among the lines dropped is refused by its id, and the
/// work under way is cancelled. The echo is the first line held, so the
/// requests held are one fewer than the lines held. The adapter reads every
/// refusal and the cancel, in order, as one step, even when it reads nothing
/// until its input pipe is full.
#[test]
fn every_request_dropped_from_behind_an_echo_is_refused_in_one_step() {
	let mut plug = opened();
	plug.prompt(7, "x");
	plug.prompt(8, "y");
	assert_eq!(read(&mut plug, echo("m")).events, []);
	let asked = |n: usize| json!({"jsonrpc": "2.0", "id": n, "method": "session/request_permission", "params": {"sessionId": SESSION}});
	for n in 0..MAX_HELD_LINES - 1 {
		let held = read(&mut plug, asked(n));
		assert!(held.lines.is_empty() && held.events.is_empty(), "{n}");
	}
	let dropped = read(&mut plug, asked(MAX_HELD_LINES - 1));
	let written = parsed(&dropped.lines);
	let (cancel, refused) = written.split_last().unwrap();
	let ids: Vec<Value> = refused.iter().map(|line| line["id"].clone()).collect();
	assert_eq!(ids, (0..MAX_HELD_LINES).map(|n| json!(n)).collect::<Vec<_>>());
	assert_eq!(cancel["method"], "session/cancel");
	let (queued, received) = through_a_late_reader(dropped.lines.clone());
	assert!(matches!(queued, Ok(true)), "{queued:?}");
	assert_eq!(received, dropped.lines.concat());
}

mod confined;
mod failures;
mod opening;
mod recorded;
