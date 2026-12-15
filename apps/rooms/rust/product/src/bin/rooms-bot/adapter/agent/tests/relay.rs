//! What the agent hands on for a plug that relays a published adapter: the
//! client's capabilities and MCP servers, the adapter's state as written,
//! a child session's updates, and the adapter's own questions.
use super::*;
use crate::bot::adapter::{
	io::through_a_late_reader,
	plug::MAX_ASKS,
	published::{Launch, MODE_IS_THE_OPERATORS, Published, UPDATE_THE_ADAPTER},
};

/// A plug that relays MCP servers makes the agent offer stdio servers, and
/// the session it opens carries the client's capabilities and servers.
#[test]
fn the_client_capabilities_and_servers_reach_the_plug() {
	let mut agent = Agent::new(
		"script",
		Script {
			relays: true,
			..Script::default()
		},
	);
	let capabilities = json!({"elicitation": {"form": {}}});
	let initialize = json!({"protocolVersion": 2, "capabilities": capabilities});
	let answered = lines(&agent.client(&request(0, "initialize", initialize)));
	assert_eq!(
		answered[0]["result"]["capabilities"]["session"],
		json!({"systemPrompt": {"mode": {"override": {}}}, "prompt": {"delivery": {"steer": {}}}, "mcp": {"stdio": {}}})
	);
	let servers = json!([{"name": "rooms", "command": "/bin/rooms", "args": [], "env": []}]);
	agent.client(&request(1, "session/new", json!({"cwd": "/w", "mcpServers": servers})));
	assert_eq!(agent.plug.opened[0].client, capabilities);
	assert_eq!(agent.plug.opened[0].servers, servers);

	let mut agent = super::agent();
	agent.client(&request(0, "initialize", json!({"protocolVersion": 2})));
	agent.client(&request(1, "session/new", json!({"cwd": "/w"})));
	assert_eq!(agent.plug.opened[0].client, json!({}), "no capabilities named");
	assert_eq!(agent.plug.opened[0].servers, json!([]), "no servers given");

	let mut agent = super::agent();
	agent.client(&request(0, "initialize", json!({"protocolVersion": 2})));
	let refused = lines(&agent.client(&request(1, "session/new", json!({"cwd": "/w", "mcpServers": {}}))));
	assert_eq!(
		refused[0]["error"]["code"],
		rpc::INVALID_PARAMS,
		"servers that are not a list"
	);
}

/// The harness's state goes to the client as written, so what it says of
/// background work and failure survives. Running and waiting on the client
/// are work under way, and idle ends it and the origin with it.
#[test]
fn the_harness_state_goes_to_the_client_as_written() {
	let mut agent = opened(None);
	let running = json!({"sessionUpdate": "state_update", "state": "running", "background": {"toolCalls": []}});
	let said = harness(&mut agent, [Event::State(running.clone())]);
	assert_eq!(said[0]["params"]["update"], running);
	agent.client(&prompt(5, "first"));
	let taken = harness(&mut agent, [Event::Taken(1)]);
	assert_eq!(taken.len(), 2, "no second running state: {taken:?}");
	let waiting = json!({"sessionUpdate": "state_update", "state": "requires_action"});
	assert_eq!(
		harness(&mut agent, [Event::State(waiting.clone())])[0]["params"]["update"],
		waiting
	);
	let failed = json!({"sessionUpdate": "state_update", "state": "idle", "stopReason": "error",
		"error": {"code": -32603, "message": "boom"}});
	let ended = harness(
		&mut agent,
		[
			Event::State(failed.clone()),
			Event::Update(json!({"sessionUpdate": "agent_message_chunk", "messageId": "late"})),
		],
	);
	assert_eq!(ended[0]["params"]["update"], failed);
	assert_eq!(
		work_origins::of(&ended[1]["params"]["update"]),
		None,
		"idle ends the origin"
	);
	let closed = lines(&agent.client(&request(6, "session/close", json!({"sessionId": SESSION}))));
	assert_eq!(closed.last().unwrap()["result"], json!({}), "idle work closes at once");
}

/// A resumed session reports the state the harness gave as it resumed
/// before the answer, in place of the agent's own idle.
#[test]
fn a_resumed_session_reports_the_harness_state_before_its_answer() {
	let mut agent = agent();
	agent.client(&request(0, "initialize", json!({"protocolVersion": 2})));
	agent.client(&request(
		1,
		"session/resume",
		json!({"cwd": "/w", "sessionId": SESSION}),
	));
	let idle = json!({"sessionUpdate": "state_update", "state": "idle"});
	let history = json!({"sessionUpdate": "agent_message", "messageId": "old"});
	assert!(harness(&mut agent, [Event::State(idle.clone()), Event::Update(history.clone())]).is_empty());
	let answered = harness(
		&mut agent,
		[Event::Opened {
			session: SESSION.into(),
			options: Value::Null,
			commands: None,
		}],
	);
	assert_eq!(answered[0]["params"]["update"], idle);
	assert_eq!(answered[1]["params"]["update"], history);
	assert_eq!(answered[2]["result"], json!({}), "no settings named");
	assert_eq!(answered.len(), 3);
}

/// A child session's update goes to the client under the child's id.
#[test]
fn a_child_update_keeps_its_session() {
	let mut agent = opened(None);
	let update = json!({"sessionUpdate": "agent_message_chunk", "messageId": "c1"});
	let said = harness(
		&mut agent,
		[Event::ChildUpdate {
			session: "child".into(),
			update: update.clone(),
		}],
	);
	assert_eq!(
		said[0],
		json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "child", "update": update}})
	);
}

/// A question of any method goes to the client as the harness asked it,
/// with the open session's id only where it names none.
#[test]
fn a_question_keeps_its_method_and_session() {
	let mut agent = opened(None);
	let asked = harness(
		&mut agent,
		[Event::Ask {
			key: "7".into(),
			method: "session/request_permission".to_owned().into(),
			params: json!({"sessionId": "child", "title": "Run it?"}),
		}],
	);
	assert_eq!(asked[0]["method"], "session/request_permission");
	assert_eq!(asked[0]["params"]["sessionId"], "child");
}

/// A question the harness withdraws is withdrawn from the client under the
/// id the agent gave it, and the client's late answer reaches no plug. A
/// withdrawal of no waiting question says nothing.
#[test]
fn a_withdrawn_question_is_withdrawn_from_the_client() {
	let mut agent = opened(None);
	let asked = harness(
		&mut agent,
		[Event::Ask {
			key: "7".into(),
			method: "session/request_permission".into(),
			params: json!({"title": "Run it?"}),
		}],
	);
	let id = asked[0]["id"].clone();
	assert_eq!(
		harness(&mut agent, [Event::Withdrawn("7".into())]),
		[json!({"jsonrpc": "2.0", "method": "$/cancel_request", "params": {"requestId": id}})]
	);
	let late = json!({"jsonrpc": "2.0", "id": id, "result": {"outcome": {"outcome": "cancelled"}}});
	agent.client(&late.to_string());
	assert!(agent.plug.answers.is_empty(), "{:?}", agent.plug.answers);
	assert!(harness(&mut agent, [Event::Withdrawn("7".into())]).is_empty());
}

/// Behind a plug that reports the harness's state, one prompt makes one
/// `running` state, the harness's own: the published adapter echoes the
/// prompt, answers it, then reports that it runs. The permission mode the
/// session opened in is neither shown to the client nor changed by it.
#[test]
fn a_prompt_to_a_published_adapter_reports_running_once() {
	let (mut agent, opened) = published();
	assert_eq!(opened[0]["result"]["sessionId"], SESSION);
	assert_eq!(
		opened[0]["result"]["configOptions"],
		json!([]),
		"the client is never offered the permission mode"
	);
	let set = json!({"sessionId": SESSION, "configId": "mode", "type": "id", "value": "default"});
	let refused = agent.client(&request(9, "session/set_config_option", set));
	assert!(refused.harness.is_empty(), "{:?}", refused.harness);
	let refused = lines(&refused);
	assert_eq!(refused[0]["id"], 9);
	assert_eq!(refused[0]["error"]["message"], MODE_IS_THE_OPERATORS);

	let reply = |id: u64, result: Value| json!({"jsonrpc": "2.0", "id": id, "result": result}).to_string();
	let update = |update: Value| {
		json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": SESSION, "update": update}})
			.to_string()
	};
	let mut said = lines(&agent.client(&prompt(2, "hi")));
	let echo = json!({"sessionUpdate": "user_message", "messageId": "m",
		"content": [{"type": "text", "text": "hi"}]});
	let running = json!({"sessionUpdate": "state_update", "state": "running", "background": {"toolCalls": []}});
	for line in [
		update(echo),
		reply(2, json!({"messageId": "m"})),
		update(running.clone()),
	] {
		said.extend(lines(&agent.harness(&line)));
	}
	let states: Vec<&Value> = said
		.iter()
		.map(|line| &line["params"]["update"])
		.filter(|update| update["sessionUpdate"] == "state_update")
		.collect();
	assert_eq!(states, [&running], "{said:?}");
	assert!(
		said.iter().any(|line| line["id"] == 2),
		"the prompt is answered: {said:?}"
	);
}

/// A close answers every question the adapter asked as cancelled, then
/// cancels and closes the session, as one step the adapter reads whole and
/// in order, even when it reads nothing until its input pipe is full.
#[test]
fn a_close_withdraws_every_open_ask_and_the_adapter_reads_it_whole() {
	let (mut agent, _) = published();
	// Ids this long make the step's lines outgrow the pipe the adapter reads.
	let ids: Vec<Value> = (0..MAX_ASKS).map(|n| json!(format!("{n:0>400}"))).collect();
	for id in &ids {
		let asked = json!({"jsonrpc": "2.0", "id": id, "method": "session/request_permission",
			"params": {"sessionId": SESSION}});
		assert_eq!(lines(&agent.harness(&asked.to_string())).len(), 1);
	}
	let closed = agent.client(&request(9, "session/close", json!({"sessionId": SESSION})));
	let written: Vec<Value> = closed
		.harness
		.iter()
		.map(|line| serde_json::from_str(line).unwrap())
		.collect();
	assert_eq!(written.len(), MAX_ASKS + 2);
	let refused: Vec<&Value> = written[..MAX_ASKS].iter().map(|line| &line["id"]).collect();
	assert_eq!(refused, ids.iter().collect::<Vec<_>>());
	assert!(
		written[..MAX_ASKS]
			.iter()
			.all(|line| line["result"] == json!({"outcome": {"outcome": "cancelled"}}))
	);
	assert_eq!(written[MAX_ASKS]["method"], "session/cancel");
	assert_eq!(written[MAX_ASKS + 1]["method"], "session/close");
	let (queued, read) = through_a_late_reader(closed.harness.clone());
	assert!(matches!(queued, Ok(true)), "{queued:?}");
	assert_eq!(read, closed.harness.concat());
}

/// A stop answers each question the adapter asked as ACP has a client answer
/// one whose work was cancelled: a permission request with the `cancelled`
/// outcome and a form with the `cancel` action. Any other request hears the
/// code for a cancelled request. The answers go ahead of the cancel.
#[test]
fn a_stop_answers_each_open_question_cancelled_before_it_cancels() {
	let (mut agent, _) = published();
	for (id, method) in [
		(1, "session/request_permission"),
		(2, "elicitation/create"),
		(3, "fs/read_text_file"),
	] {
		let asked = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": {"sessionId": SESSION}});
		assert_eq!(lines(&agent.harness(&asked.to_string())).len(), 1, "{method}");
	}
	let cancel = json!({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": SESSION}});
	let stopped = agent.client(&cancel.to_string());
	let written: Vec<Value> = stopped
		.harness
		.iter()
		.map(|line| serde_json::from_str(line).unwrap())
		.collect();
	assert_eq!(
		written[..3],
		[
			json!({"jsonrpc": "2.0", "id": 1, "result": {"outcome": {"outcome": "cancelled"}}}),
			json!({"jsonrpc": "2.0", "id": 2, "result": {"action": "cancel"}}),
			json!({"jsonrpc": "2.0", "id": 3, "error": {"code": rpc::REQUEST_CANCELLED,
				"message": "the client withdrew the request"}}),
		]
	);
	assert_eq!(written[3]["method"], "session/cancel");
	assert_eq!(written.len(), 4);
}

/// A close ends the work the session knows of even when the adapter's idle
/// waits behind an echo no answer named yet: the client reads the work end
/// cancelled, each prompt that waits refused, and the close answered.
#[test]
fn a_close_ends_the_work_whose_idle_waits_behind_an_echo() {
	let (mut agent, _) = published();
	let reply = |id: u64, result: Value| json!({"jsonrpc": "2.0", "id": id, "result": result}).to_string();
	let update = |update: Value| {
		json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": SESSION, "update": update}})
			.to_string()
	};
	let echo = |message: &str| update(json!({"sessionUpdate": "user_message", "messageId": message}));
	agent.client(&prompt(2, "first"));
	for line in [
		echo("m"),
		reply(2, json!({"messageId": "m"})),
		update(json!({"sessionUpdate": "state_update", "state": "running"})),
	] {
		agent.harness(&line);
	}
	agent.client(&prompt(3, "second"));
	agent.client(&prompt(4, "third"));
	for line in [
		echo("b"),
		update(json!({"sessionUpdate": "state_update", "state": "idle", "stopReason": "end_turn"})),
	] {
		assert_eq!(
			lines(&agent.harness(&line)),
			Vec::<Value>::new(),
			"held behind the echo"
		);
	}
	let closing = agent.client(&request(9, "session/close", json!({"sessionId": SESSION})));
	let close: Value = serde_json::from_str(closing.harness.last().unwrap()).unwrap();
	assert_eq!(close["method"], "session/close");
	let mut said = lines(&closing);
	said.extend(lines(&agent.harness(&reply(close["id"].as_u64().unwrap(), json!({})))));
	let ended = said
		.iter()
		.position(|line| line["params"]["update"]["sessionUpdate"] == "state_update")
		.unwrap_or_else(|| panic!("no end of the work: {said:?}"));
	assert_eq!(
		said[ended]["params"]["update"],
		json!({"sessionUpdate": "state_update", "state": "idle", "stopReason": "cancelled"})
	);
	for id in [3, 4] {
		let refused = said
			.iter()
			.find(|line| line["id"] == id)
			.unwrap_or_else(|| panic!("{id}: {said:?}"));
		assert_eq!(refused["error"]["code"], rpc::REQUEST_CANCELLED, "{refused}");
	}
	assert_eq!(said.last().unwrap()["id"], 9, "{said:?}");
	assert_eq!(said.last().unwrap()["result"], json!({}), "{said:?}");
}

/// An agent over a relay whose adapter opened the session in the mode
/// asked, and what the agent told the client as it opened.
fn published() -> (Agent<Published>, Vec<Value>) {
	let mut agent = Agent::new(
		"claude",
		Published::new(Ok(Launch {
			program: "claude-agent-acp".into(),
			env: Vec::new(),
			prepare: Vec::new(),
			mode: "bypassPermissions",
			withheld: UPDATE_THE_ADAPTER,
			meta: None,
			servers: true,
			forms: None,
			failures: None,
			confined: false,
		})),
	);
	let reply = |id: u64, result: Value| json!({"jsonrpc": "2.0", "id": id, "result": result}).to_string();
	agent.client(&request(0, "initialize", json!({"protocolVersion": 2})));
	assert!(
		agent
			.client(&request(1, "session/new", json!({"cwd": "/w"})))
			.start
			.is_some()
	);
	agent.harness(&reply(
		0,
		json!({"protocolVersion": 2, "capabilities": {"session": {}}}),
	));
	let opened = lines(&agent.harness(&reply(
		1,
		json!({"sessionId": SESSION, "configOptions": [{"configId": "mode", "currentValue": "bypassPermissions"}]}),
	)));
	(agent, opened)
}
