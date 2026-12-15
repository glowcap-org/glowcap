//! How a session closes: the work it stops, the prompts it waits for, and
//! what a question or an exit does while the close waits.
use super::*;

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
		commands: None,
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
