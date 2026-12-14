//! The agent against a scripted plug: what it answers its client for each
//! request and for each event the plug reports.
use super::*;
use serde_json::json;
use std::collections::VecDeque;

/// A plug that answers with what the test queued, and records what the
/// agent handed it.
#[derive(Default)]
struct Script {
	/// The out each next call returns, or an empty one.
	outs: VecDeque<Out>,
	start: Option<Result<(), Refusal>>,
	opened: Vec<Open>,
	prompts: Vec<(u64, String)>,
	cancelled: usize,
	closed: usize,
	answers: Vec<(String, Option<Value>)>,
	/// Each answer, cancel, and close the agent handed the plug, in order.
	calls: Vec<String>,
	/// Whether the plug hands its harness the session's MCP servers.
	relays: bool,
}

impl Script {
	fn next(&mut self) -> Out {
		self.outs.pop_front().unwrap_or_default()
	}
}

impl Plug for Script {
	fn start(&mut self, open: &Open) -> Result<Start, Refusal> {
		self.start.clone().unwrap_or(Ok(()))?;
		self.opened.push(Open {
			cwd: open.cwd.clone(),
			system: open.system.clone(),
			resume: open.resume.clone(),
			servers: open.servers.clone(),
			client: open.client.clone(),
		});
		Ok(Start {
			program: "harness".into(),
			args: Vec::new(),
			cwd: open.cwd.clone(),
			lines: vec!["hello\n".into()],
		})
	}
	fn read(&mut self, _line: &str) -> Out {
		self.next()
	}
	fn skipped(&mut self, _skipped: &Skipped) -> Option<Out> {
		Some(self.next())
	}
	fn prompt(&mut self, token: u64, text: &str) -> Out {
		self.prompts.push((token, text.to_owned()));
		self.next()
	}
	fn cancel(&mut self) -> Out {
		self.cancelled += 1;
		self.calls.push("cancel".into());
		self.next()
	}
	fn close(&mut self) -> Out {
		self.closed += 1;
		self.calls.push("close".into());
		self.next()
	}
	fn set(&mut self, _token: u64, config: &str, _value: &Value) -> Result<Out, Refusal> {
		if config == "nope" {
			return Err(Refusal::new(rpc::INVALID_PARAMS, "no such setting"));
		}
		Ok(self.next())
	}
	fn answer(&mut self, key: &str, result: Option<&Value>) -> Out {
		self.answers.push((key.to_owned(), result.cloned()));
		self.calls.push(format!("answer {key}"));
		self.next()
	}
	fn exited(&mut self, code: Option<i32>, _stderr: &str) -> Refusal {
		Refusal::new(rpc::INTERNAL_ERROR, format!("exited {code:?}"))
	}
	fn relays_servers(&self) -> bool {
		self.relays
	}
}

fn agent() -> Agent<Script> {
	Agent::new("script", Script::default())
}

fn request(id: u64, method: &str, params: Value) -> String {
	json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}).to_string()
}

fn lines(turned: &Turned) -> Vec<Value> {
	turned
		.client
		.iter()
		.map(|line| serde_json::from_str(line).unwrap())
		.collect()
}

/// The harness says something, as the plug's next out.
fn harness(agent: &mut Agent<Script>, events: impl IntoIterator<Item = Event>) -> Vec<Value> {
	lines(&agent.harness_events(events))
}

impl Agent<Script> {
	/// What the agent turns when the harness writes a line the plug reads
	/// as `events`.
	fn harness_events(&mut self, events: impl IntoIterator<Item = Event>) -> Turned {
		self.plug.outs.push_back(Out::events(events));
		self.harness("line")
	}
}

const SESSION: &str = "s-1";

fn opened(resume: Option<&str>) -> Agent<Script> {
	let mut agent = agent();
	agent.client(&request(0, "initialize", json!({"protocolVersion": 2})));
	let mut params =
		json!({"cwd": "/w", "systemPrompt": {"mode": "append", "content": [{"type": "text", "text": "be brief"}]}});
	let method = match resume {
		Some(session) => {
			params["sessionId"] = json!(session);
			"session/resume"
		}
		None => "session/new",
	};
	let turned = agent.client(&request(1, method, params));
	assert!(turned.start.is_some());
	harness(
		&mut agent,
		[Event::Opened {
			session: SESSION.into(),
			options: json!([]),
		}],
	);
	agent
}

fn prompt(id: u64, text: &str) -> String {
	request(
		id,
		"session/prompt",
		json!({"sessionId": SESSION, "prompt": [{"type": "text", "text": text}]}),
	)
}

#[test]
fn initialize_offers_the_system_prompt_and_steering() {
	let mut agent = agent();
	let answered = lines(&agent.client(&request(0, "initialize", json!({"protocolVersion": 2}))));
	assert_eq!(answered[0]["result"]["protocolVersion"], 2);
	assert_eq!(
		answered[0]["result"]["capabilities"],
		json!({"session": {"systemPrompt": {}, "prompt": {"delivery": {"steer": {}}}}})
	);
	assert!(work_origins::offered(&answered[0]["result"]));
	let again = lines(&agent.client(&request(1, "initialize", json!({"protocolVersion": 2}))));
	assert_eq!(again[0]["error"]["code"], rpc::INVALID_REQUEST);

	let later = lines(&self::agent().client(&request(0, "initialize", json!({"protocolVersion": 3}))));
	assert_eq!(
		later[0]["result"]["protocolVersion"], 2,
		"a client of a later version hears 2"
	);
	let mut agent = self::agent();
	let earlier = lines(&agent.client(&request(0, "initialize", json!({"protocolVersion": 1}))));
	assert_eq!(earlier[0]["error"]["code"], rpc::UNSUPPORTED_VERSION);
	assert_eq!(earlier[0]["error"]["data"], json!({"requested": 1, "supported": [2]}));
	let retried = lines(&agent.client(&request(1, "initialize", json!({"protocolVersion": 2}))));
	assert_eq!(
		retried[0]["result"]["protocolVersion"], 2,
		"a refused version leaves the agent fresh"
	);
}

/// The harness starts for the session the client asked for, and what the
/// plug reports before the session opens waits for its answer.
#[test]
fn a_session_opens_when_the_harness_names_it() {
	let mut agent = agent();
	agent.client(&request(0, "initialize", json!({"protocolVersion": 2})));
	let params =
		json!({"cwd": "/w", "systemPrompt": {"mode": "append", "content": [{"type": "text", "text": "be brief"}]}});
	let turned = agent.client(&request(1, "session/new", params));
	assert_eq!(turned.start.unwrap().lines, ["hello\n"]);
	assert!(turned.client.is_empty());
	assert_eq!(agent.plug.opened[0].system.as_deref(), Some("be brief"));
	let notice = json!({"sessionUpdate": "notice", "severity": "info", "title": "early"});
	assert!(harness(&mut agent, [Event::Update(notice.clone())]).is_empty());
	let answered = harness(
		&mut agent,
		[Event::Opened {
			session: SESSION.into(),
			options: json!([{"configId": "model"}]),
		}],
	);
	assert_eq!(
		answered[0]["result"],
		json!({"sessionId": SESSION, "configOptions": [{"configId": "model"}]})
	);
	assert_eq!(answered[1]["params"], json!({"sessionId": SESSION, "update": notice}));
}

/// A resumed session reports that it is idle before the answer, which keeps
/// the client's id. A harness that opened another session is refused.
#[test]
fn a_resumed_session_is_idle_before_its_answer() {
	let mut agent = agent();
	agent.client(&request(0, "initialize", json!({"protocolVersion": 2})));
	agent.client(&request(
		1,
		"session/resume",
		json!({"cwd": "/w", "sessionId": SESSION}),
	));
	assert_eq!(agent.plug.opened[0].resume.as_deref(), Some(SESSION));
	let answered = harness(
		&mut agent,
		[Event::Opened {
			session: SESSION.into(),
			options: json!([]),
		}],
	);
	assert_eq!(
		answered[0]["params"]["update"],
		json!({"sessionUpdate": "state_update", "state": "idle"})
	);
	assert_eq!(answered[1]["result"], json!({"configOptions": []}));

	let mut agent = super::tests::agent();
	agent.client(&request(0, "initialize", json!({"protocolVersion": 2})));
	agent.client(&request(
		1,
		"session/resume",
		json!({"cwd": "/w", "sessionId": SESSION}),
	));
	let answered = harness(
		&mut agent,
		[Event::Opened {
			session: "other".into(),
			options: json!([]),
		}],
	);
	assert_eq!(
		answered.as_slice(),
		[json!({"jsonrpc": "2.0", "id": 1, "error": {
			"code": rpc::INTERNAL_ERROR, "message": "the harness opened a different session"
		}})]
	);
}

#[test]
fn an_opening_the_agent_cannot_serve_is_refused_without_starting_the_harness() {
	let mut agent = agent();
	let early = lines(&agent.client(&request(1, "session/new", json!({"cwd": "/w"}))));
	assert_eq!(early[0]["error"]["code"], rpc::INVALID_REQUEST);
	agent.client(&request(0, "initialize", json!({"protocolVersion": 2})));
	for params in [
		json!({}),
		json!({"cwd": "/w", "systemPrompt": {"mode": "replace", "content": []}}),
	] {
		let turned = agent.client(&request(2, "session/new", params.clone()));
		assert!(turned.start.is_none(), "{params}");
		assert_eq!(lines(&turned)[0]["error"]["code"], rpc::INVALID_PARAMS, "{params}");
	}
	let turned = agent.client(&request(3, "session/resume", json!({"cwd": "/w"})));
	assert_eq!(lines(&turned)[0]["error"]["code"], rpc::INVALID_PARAMS);
	agent.plug.start = Some(Err(Refusal::new(rpc::RESOURCE_NOT_FOUND, "gone")));
	let turned = agent.client(&request(4, "session/resume", json!({"cwd": "/w", "sessionId": "x"})));
	assert_eq!(lines(&turned)[0]["error"]["code"], rpc::RESOURCE_NOT_FOUND);
}

/// A prompt the harness takes is echoed and answered by its message id, and
/// work that begins reports running once. A second prompt joins the work.
#[test]
fn a_taken_prompt_is_echoed_answered_and_runs() {
	let mut agent = opened(None);
	agent.client(&prompt(5, "first"));
	assert_eq!(agent.plug.prompts, [(1, "first".to_owned())]);
	let answered = harness(&mut agent, [Event::Taken(1), Event::Working]);
	assert_eq!(answered[0]["params"]["update"]["sessionUpdate"], "user_message");
	assert_eq!(
		answered[0]["params"]["update"]["content"],
		json!([{"type": "text", "text": "first"}])
	);
	assert_eq!(
		answered[1],
		json!({"jsonrpc": "2.0", "id": 5, "result": {"messageId": "u1"}})
	);
	assert_eq!(
		answered[2]["params"]["update"],
		json!({"sessionUpdate": "state_update", "state": "running"})
	);
	assert_eq!(answered.len(), 3, "work that is under way is not reported again");

	let steer = request(
		6,
		"session/prompt",
		json!({"sessionId": SESSION, "delivery": "steer", "prompt": [{"type": "text", "text": "also"}]}),
	);
	agent.client(&steer);
	let answered = harness(&mut agent, [Event::Taken(2)]);
	assert_eq!(answered[1]["result"]["messageId"], "u2");
	assert_eq!(answered.len(), 2);

	let idle = harness(&mut agent, [Event::Idle(Stop::EndTurn)]);
	assert_eq!(
		idle[0]["params"]["update"],
		json!({"sessionUpdate": "state_update", "state": "idle", "stopReason": "end_turn"})
	);
	assert!(
		harness(&mut agent, [Event::Idle(Stop::EndTurn)]).is_empty(),
		"an idle session stays idle"
	);
}

#[test]
fn a_prompt_the_agent_cannot_deliver_is_refused() {
	let mut agent = opened(None);
	for params in [
		json!({"sessionId": SESSION, "delivery": "queue", "prompt": [{"type": "text", "text": "x"}]}),
		json!({"sessionId": SESSION, "prompt": [{"type": "image", "data": "x"}]}),
		json!({"sessionId": SESSION, "prompt": []}),
	] {
		let refused = lines(&agent.client(&request(7, "session/prompt", params.clone())));
		assert_eq!(refused[0]["error"]["code"], rpc::INVALID_PARAMS, "{params}");
	}
	let other = request(
		8,
		"session/prompt",
		json!({"sessionId": "other", "prompt": [{"type": "text", "text": "x"}]}),
	);
	assert_eq!(
		lines(&agent.client(&other))[0]["error"]["code"],
		rpc::RESOURCE_NOT_FOUND
	);
	assert!(agent.plug.prompts.is_empty());
	agent.client(&prompt(9, "x"));
	let refused = harness(
		&mut agent,
		[Event::Refused(1, Refusal::new(rpc::AUTH_REQUIRED, "sign in"))],
	);
	assert_eq!(
		refused[0]["error"],
		json!({"code": rpc::AUTH_REQUIRED, "message": "sign in"})
	);
}

/// Work that fails settles with its error, classified when the plug knows
/// the class.
#[test]
fn failed_work_settles_with_its_classified_error() {
	let mut agent = opened(None);
	harness(&mut agent, [Event::Working]);
	let refusal = Refusal::new(rpc::INTERNAL_ERROR, "529: busy").of_kind("overloaded");
	let idle = harness(&mut agent, [Event::Idle(Stop::Failed(refusal))]);
	assert_eq!(
		idle[0]["params"]["update"],
		json!({"sessionUpdate": "state_update", "state": "idle", "stopReason": "error",
			"error": {"code": rpc::INTERNAL_ERROR, "message": "529: busy", "data": {"kind": "overloaded"}}})
	);
	harness(&mut agent, [Event::Working]);
	agent.client(&json!({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": SESSION}}).to_string());
	assert_eq!(agent.plug.cancelled, 1);
	let idle = harness(&mut agent, [Event::Idle(Stop::Cancelled)]);
	assert_eq!(idle[0]["params"]["update"]["stopReason"], "cancelled");
}

/// A question the harness asks is the agent's request, numbered by the
/// agent, and its answer goes back to the plug under the plug's key.
#[test]
fn a_question_goes_to_the_client_and_its_answer_to_the_plug() {
	let mut agent = opened(None);
	let asked = harness(
		&mut agent,
		[Event::Ask {
			key: "d1".into(),
			method: "elicitation/create".into(),
			params: json!({"mode": "form"}),
		}],
	);
	assert_eq!(asked[0]["method"], "elicitation/create");
	assert_eq!(asked[0]["params"], json!({"mode": "form", "sessionId": SESSION}));
	let id = asked[0]["id"].clone();
	let answer = json!({"jsonrpc": "2.0", "id": id, "result": {"action": "accept", "content": {"answer": "yes"}}});
	agent.client(&answer.to_string());
	agent.client(&answer.to_string());
	assert_eq!(
		agent.plug.answers,
		[(
			"d1".to_owned(),
			Some(json!({"action": "accept", "content": {"answer": "yes"}}))
		)]
	);
}

#[test]
fn a_setting_change_answers_with_the_settings_it_left() {
	let mut agent = opened(None);
	let set = |id: u64, config: &str| {
		request(
			id,
			"session/set_config_option",
			json!({"sessionId": SESSION, "configId": config, "type": "id", "value": "v"}),
		)
	};
	agent.client(&set(10, "model"));
	let settled = harness(
		&mut agent,
		[Event::Settled(
			1,
			Ok(json!([{"configId": "model", "currentValue": "v"}])),
		)],
	);
	assert_eq!(
		settled[0],
		json!({"jsonrpc": "2.0", "id": 10, "result": {"configOptions": [{"configId": "model", "currentValue": "v"}]}})
	);
	let refused = lines(&agent.client(&set(11, "nope")));
	assert_eq!(refused[0]["error"]["code"], rpc::INVALID_PARAMS);
	let changed = harness(&mut agent, [Event::Options(json!([]))]);
	assert_eq!(
		changed[0]["params"]["update"],
		json!({"sessionUpdate": "config_option_update", "configOptions": []})
	);
}

/// When the harness exits, the opening, the work under way, and every
/// request that waits on it fail with the plug's reason.
#[test]
fn a_harness_that_exits_fails_everything_that_waits_on_it() {
	let mut agent = agent();
	agent.client(&request(0, "initialize", json!({"protocolVersion": 2})));
	agent.client(&request(1, "session/new", json!({"cwd": "/w"})));
	let turned = agent.exited(Some(1), "");
	assert_eq!(lines(&turned)[0]["error"]["message"], "exited Some(1)");
	assert!(turned.closed);

	let mut agent = opened(None);
	harness(&mut agent, [Event::Working]);
	agent.client(&prompt(5, "x"));
	agent.client(&request(
		6,
		"session/set_config_option",
		json!({"sessionId": SESSION, "configId": "model", "value": "v"}),
	));
	let failed = lines(&agent.exited(None, ""));
	assert_eq!(failed[0]["params"]["update"]["stopReason"], "error");
	let refused: Vec<&Value> = failed[1..].iter().map(|line| &line["id"]).collect();
	assert_eq!(refused, [&json!(5), &json!(6)]);
	assert_eq!(
		lines(&agent.client(&prompt(7, "late")))[0]["error"]["message"],
		"exited None",
		"a later prompt hears why the harness exited"
	);
}

/// A harness that exits while idle has no work to fail, so the agent keeps
/// its reason for the next request, and withdraws what it asked.
#[test]
fn a_harness_that_exits_while_idle_refuses_the_next_prompt_with_its_reason() {
	let mut agent = opened(None);
	let asked = harness(&mut agent, [ask("d1")]);
	let gone = lines(&agent.exited(Some(1), ""));
	assert_eq!(
		gone,
		[json!({"jsonrpc": "2.0", "method": "$/cancel_request", "params": {"requestId": asked[0]["id"]}})]
	);
	let refused = lines(&agent.client(&prompt(5, "x")));
	assert_eq!(refused[0]["error"]["message"], "exited Some(1)");
	let closed = lines(&agent.client(&request(6, "session/close", json!({"sessionId": SESSION}))));
	assert_eq!(closed[0]["result"], json!({}));
}

fn ask(key: &str) -> Event {
	Event::Ask {
		key: key.into(),
		method: "elicitation/create".into(),
		params: json!({"mode": "form"}),
	}
}

/// Cancelling withdraws what the agent asked for the work, and the plug
/// hears each request declined before it stops the work.
#[test]
fn cancel_withdraws_what_the_work_asked() {
	let mut agent = opened(None);
	harness(&mut agent, [Event::Working]);
	let asked = harness(&mut agent, [ask("d1")]);
	let cancel = json!({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": SESSION}});
	let withdrawn = lines(&agent.client(&cancel.to_string()));
	assert_eq!(withdrawn[0]["method"], "$/cancel_request");
	assert_eq!(withdrawn[0]["params"]["requestId"], asked[0]["id"]);
	assert_eq!(agent.plug.answers, [("d1".to_owned(), None)]);
	assert_eq!(agent.plug.calls, ["answer d1", "cancel"]);
}

#[test]
fn close_ends_the_session_and_an_unknown_method_is_refused() {
	let mut agent = opened(None);
	let unknown = lines(&agent.client(&request(3, "session/fork", json!({"sessionId": SESSION}))));
	assert_eq!(unknown[0]["error"]["code"], rpc::METHOD_NOT_FOUND);
	let closed = agent.client(&request(4, "session/close", json!({"sessionId": SESSION})));
	assert!(closed.closed);
	assert_eq!(lines(&closed)[0]["result"], json!({}));
	assert_eq!(agent.plug.closed, 1, "the plug takes back what the harness holds");
	let again = lines(&agent.client(&request(5, "session/close", json!({"sessionId": SESSION}))));
	assert_eq!(again[0]["result"], json!({}), "closing a closed session succeeds");
	let other = lines(&opened(None).client(&request(5, "session/close", json!({"sessionId": "s-9"}))));
	assert_eq!(
		other[0]["result"],
		json!({}),
		"closing a session the agent does not hold succeeds"
	);
}

fn withdrawn(token: u64) -> Event {
	Event::Refused(token, Refusal::new(rpc::REQUEST_CANCELLED, "closed"))
}

/// Closing stops the work under way and answers once the session is idle,
/// after its `cancelled` update. A prompt the plug refuses as it closes is
/// cancelled, and a later one is refused while the close waits.
#[test]
fn close_cancels_the_work_and_answers_once_it_is_idle() {
	let mut agent = opened(None);
	harness(&mut agent, [Event::Working]);
	agent.client(&prompt(5, "untaken"));
	agent.plug.outs.push_back(Out::events([withdrawn(1)]));
	let closing = agent.client(&request(6, "session/close", json!({"sessionId": SESSION})));
	assert!(!closing.closed);
	let closing = lines(&closing);
	assert_eq!(closing.len(), 1, "{closing:?}");
	assert_eq!(closing[0]["id"], 5);
	assert_eq!(closing[0]["error"]["code"], rpc::REQUEST_CANCELLED);
	assert_eq!(agent.plug.calls, ["close"]);
	let late = lines(&agent.client(&prompt(7, "late")));
	assert_eq!(late[0]["error"]["code"], rpc::INVALID_REQUEST);

	agent.plug.outs.push_back(Out::events([Event::Idle(Stop::Cancelled)]));
	let idle = agent.harness("line");
	assert!(idle.closed);
	assert_eq!(
		lines(&idle),
		[
			json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": SESSION,
				"update": {"sessionUpdate": "state_update", "state": "idle", "stopReason": "cancelled"}}}),
			json!({"jsonrpc": "2.0", "id": 6, "result": {}}),
		]
	);
	assert!(
		harness(&mut agent, [Event::Update(json!({"sessionUpdate": "notice"}))]).is_empty(),
		"a closed session sends nothing more"
	);
}

/// A close while idle waits for each prompt the harness has not answered,
/// and answers once the last one settles.
#[test]
fn close_while_idle_waits_for_each_prompt_to_settle() {
	let mut agent = opened(None);
	agent.client(&prompt(5, "unanswered"));
	let closing = agent.client(&request(6, "session/close", json!({"sessionId": SESSION})));
	assert!(!closing.closed && closing.client.is_empty());
	let settled = agent.harness("line");
	assert!(!settled.closed, "nothing settled yet");
	agent.plug.outs.push_back(Out::events([withdrawn(1)]));
	let settled = agent.harness("line");
	assert!(settled.closed);
	let settled = lines(&settled);
	assert_eq!(settled[0]["id"], 5);
	assert_eq!(settled[0]["error"]["code"], rpc::REQUEST_CANCELLED);
	assert_eq!(settled[1], json!({"jsonrpc": "2.0", "id": 6, "result": {}}));
}

/// A prompt that started work before the close reached it is inserted, and
/// the close waits for that work to stop too.
#[test]
fn close_waits_for_work_a_prompt_started_as_it_closed() {
	let mut agent = opened(None);
	agent.client(&prompt(5, "racing"));
	agent.client(&request(6, "session/close", json!({"sessionId": SESSION})));
	let taken = agent.harness_events([Event::Taken(1), Event::Working]);
	assert!(!taken.closed);
	assert!(
		lines(&taken)
			.iter()
			.any(|line| line["id"] == 5 && line.get("result").is_some())
	);
	let idle = agent.harness_events([Event::Idle(Stop::Cancelled)]);
	assert!(idle.closed);
	assert_eq!(
		lines(&idle).last().unwrap(),
		&json!({"jsonrpc": "2.0", "id": 6, "result": {}})
	);
}

/// A close of the session being resumed refuses the resume as cancelled and
/// closes at once.
#[test]
fn close_during_a_resume_cancels_it() {
	let mut agent = agent();
	agent.client(&request(0, "initialize", json!({"protocolVersion": 2})));
	agent.client(&request(
		1,
		"session/resume",
		json!({"cwd": "/w", "sessionId": SESSION}),
	));
	let closed = agent.client(&request(2, "session/close", json!({"sessionId": SESSION})));
	assert!(closed.closed);
	let closed = lines(&closed);
	assert_eq!(closed[0]["id"], 1);
	assert_eq!(closed[0]["error"]["code"], rpc::REQUEST_CANCELLED);
	assert_eq!(closed[1], json!({"jsonrpc": "2.0", "id": 2, "result": {}}));
	let opened = agent.harness_events([Event::Opened {
		session: SESSION.into(),
		options: json!([]),
	}]);
	assert!(opened.client.is_empty(), "a closed session sends nothing more");
}

/// A question the harness asks while the session closes is declined to the
/// harness at once, so its work can stop.
#[test]
fn a_question_asked_while_closing_is_declined() {
	let mut agent = opened(None);
	harness(&mut agent, [Event::Working]);
	agent.client(&request(6, "session/close", json!({"sessionId": SESSION})));
	assert!(harness(&mut agent, [ask("d1")]).is_empty());
	assert_eq!(agent.plug.calls, ["close", "answer d1"]);
}

/// A harness that exits while a close waits ends the work as cancelled and
/// answers the close.
#[test]
fn a_harness_that_exits_while_closing_answers_the_close() {
	let mut agent = opened(None);
	harness(&mut agent, [Event::Working]);
	agent.client(&request(6, "session/close", json!({"sessionId": SESSION})));
	let gone = lines(&agent.exited(Some(0), ""));
	assert_eq!(gone[0]["params"]["update"]["stopReason"], "cancelled");
	assert_eq!(gone[1], json!({"jsonrpc": "2.0", "id": 6, "result": {}}));
	assert_eq!(gone.len(), 2);
}

mod origins;
mod relay;
