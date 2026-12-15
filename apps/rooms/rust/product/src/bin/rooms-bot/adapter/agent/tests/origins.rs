//! The origin the agent gives the harness's work in a session several
//! conversations share.
use super::*;

fn said(message: &str) -> Event {
	Event::Update(json!({"sessionUpdate": "agent_message_chunk", "messageId": message}))
}

fn call(id: &str, status: &str) -> Event {
	Event::Update(json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "status": status}))
}

fn ask(params: Value) -> Event {
	Event::Ask {
		key: "d1".into(),
		method: "elicitation/create".into(),
		params,
	}
}

/// Work and a question name the prompt the harness last drew into the work
/// under way. Work that began with no prompt, as an extension's can, names
/// none until a prompt joins it, and none once it ends.
#[test]
fn work_names_the_prompt_it_came_from() {
	let mut agent = opened(None);
	let unprompted = harness(&mut agent, [Event::Working, said("m1")]);
	assert_eq!(
		unprompted[1]["params"]["update"]["sessionUpdate"],
		"agent_message_chunk"
	);
	assert_eq!(work_origins::of(&unprompted[1]["params"]["update"]), None);

	agent.client(&prompt(5, "first"));
	let joined = harness(&mut agent, [Event::Taken(1), said("m2"), ask(json!({"mode": "form"}))]);
	assert_eq!(joined[0]["result"]["messageId"], "u1");
	assert_eq!(
		work_origins::of(&joined[1]["params"]["update"]),
		None,
		"the echo is the prompt"
	);
	assert_eq!(work_origins::of(&joined[2]["params"]["update"]), Some(&json!("u1")));
	assert_eq!(joined[3]["method"], "elicitation/create");
	assert_eq!(work_origins::of(&joined[3]["params"]), Some(&json!("u1")));

	agent.client(&prompt(6, "also"));
	let token = agent.plug.prompts[1].0;
	let steered = harness(
		&mut agent,
		[Event::Taken(token), said("m3"), Event::Idle(Stop::EndTurn)],
	);
	let also = json!(format!("u{token}"));
	assert_eq!(steered[0]["result"]["messageId"], also);
	assert_eq!(work_origins::of(&steered[2]["params"]["update"]), Some(&also));
	assert_eq!(steered[3]["params"]["update"]["state"], "idle");
	assert_eq!(work_origins::of(&steered[3]["params"]["update"]), None);
	let after = harness(&mut agent, [Event::Working, said("m4")]);
	assert_eq!(work_origins::of(&after[1]["params"]["update"]), None);
}

/// A piece of work keeps the origin current when the agent first saw it. A
/// tool call begun under the first prompt still names it once a second
/// prompt joined the work, and so does a question about that call. A call
/// begun with no prompt stays unnamed.
#[test]
fn late_work_names_the_prompt_it_began_under() {
	let mut agent = opened(None);
	let unprompted = harness(&mut agent, [Event::Working, call("t0", "in_progress")]);
	assert_eq!(work_origins::of(&unprompted[1]["params"]["update"]), None);

	agent.client(&prompt(5, "first"));
	harness(&mut agent, [Event::Taken(1), call("t1", "in_progress")]);
	agent.client(&prompt(6, "also"));
	let token = agent.plug.prompts[1].0;
	let late = harness(
		&mut agent,
		[
			Event::Taken(token),
			call("t1", "completed"),
			call("t0", "completed"),
			call("t2", "in_progress"),
			ask(json!({"subject": {"type": "tool_call", "toolCall": {"toolCallId": "t1"}}})),
		],
	);
	let also = json!(format!("u{token}"));
	assert_eq!(late[0]["result"]["messageId"], also);
	assert_eq!(
		work_origins::of(&late[2]["params"]["update"]),
		Some(&json!("u1")),
		"the call begun under the first prompt"
	);
	assert_eq!(
		work_origins::of(&late[3]["params"]["update"]),
		None,
		"the call begun with no prompt"
	);
	assert_eq!(work_origins::of(&late[4]["params"]["update"]), Some(&also));
	assert_eq!(work_origins::of(&late[5]["params"]), Some(&json!("u1")));
}

/// A child session keeps the origin current when the harness announced it,
/// for its updates and its questions, which keep the child's id.
#[test]
fn a_child_session_names_the_prompt_it_began_under() {
	let mut agent = opened(None);
	agent.client(&prompt(5, "first"));
	let announced = json!({"sessionUpdate": "subagent_update", "sessionId": "child"});
	harness(&mut agent, [Event::Taken(1), Event::Update(announced)]);
	agent.client(&prompt(6, "also"));
	let token = agent.plug.prompts[1].0;
	let child = harness(
		&mut agent,
		[
			Event::Taken(token),
			Event::ChildUpdate {
				session: "child".into(),
				update: json!({"sessionUpdate": "agent_message_chunk", "messageId": "c1"}),
			},
			ask(json!({"sessionId": "child", "mode": "form"})),
		],
	);
	assert_eq!(child[2]["params"]["sessionId"], "child");
	assert_eq!(work_origins::of(&child[2]["params"]["update"]), Some(&json!("u1")));
	assert_eq!(
		child[3]["params"]["sessionId"], "child",
		"the question keeps its session"
	);
	assert_eq!(work_origins::of(&child[3]["params"]), Some(&json!("u1")));
}

/// A terminal a tool call names keeps the call's origin, even when its first
/// update comes after another prompt joined the work.
#[test]
fn a_terminal_names_the_prompt_its_call_began_under() {
	let mut agent = opened(None);
	agent.client(&prompt(5, "first"));
	let running = json!({"sessionUpdate": "tool_call_update", "toolCallId": "t1", "status": "in_progress",
		"content": [{"type": "terminal", "terminalId": "term1"}]});
	harness(&mut agent, [Event::Taken(1), Event::Update(running)]);
	agent.client(&prompt(6, "also"));
	let token = agent.plug.prompts[1].0;
	let wrote = json!({"sessionUpdate": "terminal_output_chunk", "terminalId": "term1", "data": "eA=="});
	let late = harness(&mut agent, [Event::Taken(token), Event::Update(wrote)]);
	assert_eq!(late[0]["result"]["messageId"], json!(format!("u{token}")));
	assert_eq!(work_origins::of(&late[2]["params"]["update"]), Some(&json!("u1")));
}
