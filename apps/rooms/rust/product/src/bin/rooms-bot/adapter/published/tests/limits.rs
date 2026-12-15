//! What the relay does with lines it cannot hold or tie: the lines past the
//! bound on what waits for a prompt's echo, a request of the adapter's that
//! the echo waits on, an error it cannot tie to a request, and an answer too
//! long to read.
use super::*;

/// A chunk of the reply, saying `text`.
fn chunk(text: &str) -> Value {
	json!({"sessionUpdate": "agent_message_chunk", "messageId": "r", "content": {"type": "text", "text": text}})
}

/// `line` as the scanner reports it when it is too long to read.
fn skipped(line: Value) -> Skipped {
	let mut scanner = Scanner::default();
	scanner.feed(line.to_string().as_bytes());
	scanner.finish()
}

/// Past the bound on what waits for the echo of a prompt that starts work,
/// the lines held and the next pass on in the order written. Nothing fails:
/// the prompt still waits for its echo, which ties it when it comes.
#[test]
fn too_much_before_a_starting_prompts_echo_passes_on_in_order() {
	let mut plug = opened();
	plug.prompt(7, "hello");
	for n in 0..MAX_HELD_LINES {
		assert_eq!(
			read(&mut plug, update(SESSION, chunk(&n.to_string()))),
			Out::default(),
			"{n}"
		);
	}
	let passed = read(&mut plug, update(SESSION, chunk("last")));
	assert_eq!(passed.lines, Vec::<String>::new(), "no cancel and no refusal");
	let written: Vec<Event> = (0..MAX_HELD_LINES)
		.map(|n| n.to_string())
		.chain(["last".to_owned()])
		.map(|text| Event::Update(chunk(&text)))
		.collect();
	assert_eq!(passed.events, written);
	assert_eq!(
		read(&mut plug, update(SESSION, chunk("after"))).events,
		[Event::Update(chunk("after"))]
	);
	assert_eq!(read(&mut plug, echo("a")).events, [Event::Taken(7)]);
}

/// A request of the adapter's ends the hold of a prompt that starts work,
/// because the adapter echoes that prompt only once the request is answered.
/// What was held passes on in the order written, then the request, and the
/// echo ties the prompt when it comes.
#[test]
fn a_request_before_a_starting_prompts_echo_passes_on_with_what_was_held() {
	let mut plug = opened();
	plug.prompt(7, "hello");
	let running = json!({"sessionUpdate": "state_update", "state": "running"});
	let tool = json!({"sessionUpdate": "tool_call", "toolCallId": "t1", "title": "Edit"});
	for held in [running.clone(), tool.clone()] {
		assert_eq!(read(&mut plug, update(SESSION, held)), Out::default());
	}
	let permission = json!({"jsonrpc": "2.0", "id": "p1", "method": "session/request_permission",
		"params": {"sessionId": SESSION, "toolCall": {"toolCallId": "t1"}, "options": []}});
	let passed = read(&mut plug, permission.clone());
	assert_eq!(passed.lines, Vec::<String>::new());
	assert_eq!(
		passed.events,
		[
			Event::State(running),
			Event::Update(tool),
			Event::Ask {
				key: "\"p1\"".into(),
				method: "session/request_permission".into(),
				params: permission["params"].clone(),
			},
		]
	);
	assert_eq!(read(&mut plug, echo("a")).events, [Event::Taken(7)]);
	assert_eq!(read(&mut plug, answer(2, json!({"messageId": "a"}))).events, []);
}

/// An error the adapter ties to no request says it could not read a line
/// the relay sent. Each prompt that waits is refused with the reason the
/// bot's client gives, the work under way is cancelled, and the error is
/// read at once even while a prompt that starts work waits for its echo.
#[test]
fn an_error_tied_to_no_request_refuses_each_prompt_that_waits() {
	let mut plug = opened();
	plug.prompt(7, "first");
	plug.prompt(8, "second");
	let error = json!({"code": rpc::PARSE_ERROR, "message": "bad json"});
	let out = read(&mut plug, json!({"jsonrpc": "2.0", "id": null, "error": error}));
	let refusal = Refusal::new(rpc::INTERNAL_ERROR, rpc::unread(&rpc::refusal(&error)));
	assert_eq!(
		refusal.message,
		"the adapter could not read what the bot sent: bad json"
	);
	assert_eq!(
		out.events,
		[Event::Refused(7, refusal.clone()), Event::Refused(8, refusal)]
	);
	assert_eq!(
		parsed(&out.lines),
		[json!({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": SESSION}})]
	);
	assert_eq!(
		read(&mut plug, update(SESSION, chunk("after"))).events,
		[Event::Update(chunk("after"))],
		"nothing waits for an echo"
	);
}

/// A request written while an echo waits for an answer to name it, and a
/// starting prompt waits for its own echo, waits behind the held echo. The
/// adapter answers a prompt as it inserts it, so the answer that names the
/// echo never waits on the request, and once it comes the request passes on
/// after the prompt it ties.
#[test]
fn a_request_behind_an_echo_held_for_its_answer_passes_on_when_the_answer_names_it() {
	let mut plug = opened();
	plug.prompt(7, "first");
	plug.prompt(8, "second");
	assert_eq!(read(&mut plug, echo("a")), Out::default());
	let permission = json!({"jsonrpc": "2.0", "id": "p1", "method": "session/request_permission",
		"params": {"sessionId": SESSION, "toolCall": {"toolCallId": "t1"}, "options": []}});
	assert_eq!(read(&mut plug, permission.clone()), Out::default());
	assert_eq!(
		read(&mut plug, answer(2, json!({"messageId": "a"}))).events,
		[
			Event::Taken(7),
			Event::Ask {
				key: "\"p1\"".into(),
				method: "session/request_permission".into(),
				params: permission["params"].clone(),
			},
		]
	);
	assert_eq!(read(&mut plug, echo("b")).events, [Event::Taken(8)]);
}

/// A session update too long to read leaves a warning in the open session,
/// which waits behind a starting prompt's echo as the lines around it do.
/// With no session open it is lost, and so is a notification of any other
/// method.
#[test]
fn a_notification_too_long_to_read_leaves_a_notice() {
	let notice = json!({"sessionUpdate": "notice", "severity": "warning",
		"title": "An update from the agent was too long to read and was skipped."});
	let long = || skipped(update(SESSION, chunk("x")));
	let mut plug = opened();
	let out = plug.skipped(&long()).expect("the session goes on");
	assert_eq!(out, Out::events([Event::Update(notice.clone())]));

	let other = skipped(json!({"jsonrpc": "2.0", "method": "_codex/progress",
		"params": {"sessionId": SESSION, "text": "x"}}));
	assert_eq!(plug.skipped(&other), Some(Out::default()));

	plug.prompt(7, "hello");
	assert_eq!(plug.skipped(&long()), Some(Out::default()));
	assert_eq!(
		read(&mut plug, echo("a")).events,
		[Event::Taken(7), Event::Update(notice)]
	);

	let mut fresh = super::plug();
	assert_eq!(fresh.skipped(&long()), Some(Out::default()));
}

/// An answer too long to read settles the relay's request it answers as
/// refused, and the session goes on: a prompt is refused, a setting change
/// is refused, and a close ends the session as a refused close does. An
/// answer whose id names no request of the relay's ends the session.
#[test]
fn an_answer_too_long_to_read_fails_its_own_request() {
	let too_long = Refusal::new(rpc::INTERNAL_ERROR, rpc::TOO_LONG_ANSWER);
	let mut plug = opened();
	plug.prompt(7, "x");
	let refused = plug
		.skipped(&skipped(answer(2, json!({"messageId": "a"}))))
		.expect("the session goes on");
	assert_eq!(refused.events, [Event::Refused(7, too_long.clone())]);

	plug.set(9, "model", &json!("deep")).unwrap();
	let refused = plug
		.skipped(&skipped(answer(3, json!({}))))
		.expect("the session goes on");
	assert_eq!(refused.events, [Event::Settled(9, Err(too_long))]);

	read(&mut plug, state("running"));
	let closing = parsed(&plug.close().lines);
	let id = closing[1]["id"].as_u64().unwrap();
	let closed = plug
		.skipped(&skipped(answer(id, json!({}))))
		.expect("the close settles");
	assert_eq!(closed.events, [Event::Idle(Stop::Cancelled)]);

	let mut plug = opened();
	plug.prompt(7, "x");
	assert_eq!(
		plug.skipped(&skipped(answer(99, json!({})))),
		None,
		"no request of the relay's"
	);
	let unnamed = json!({"jsonrpc": "2.0", "id": "a", "result": {}});
	assert_eq!(plug.skipped(&skipped(unnamed)), None, "an id the relay never gives");
}

/// An answer too long to read while the session opens fails the opening.
#[test]
fn an_opening_answer_too_long_to_read_fails_the_opening() {
	let mut plug = plug();
	plug.start(&open(None, json!([]))).unwrap();
	read(&mut plug, answer(0, offering()));
	let failed = plug
		.skipped(&skipped(answer(1, session())))
		.expect("the opening settles");
	assert_eq!(
		failed.events,
		[Event::NotOpened(Refusal::new(
			rpc::INTERNAL_ERROR,
			rpc::TOO_LONG_ANSWER
		))]
	);
}
