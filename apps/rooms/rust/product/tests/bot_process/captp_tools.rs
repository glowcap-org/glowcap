//! A conversation agent's MCP tools act in its own conversation, each tool
//! enforces exactly the arguments its schema requires, a call its client
//! cancels stops waiting, and a call that outlives its turn answers that the
//! turn changed.
use super::captp::World;
use super::mcp::Client;
use super::rig::eventually;
use serde_json::{Value, json};
use std::path::PathBuf;

/// A turn held open in the bot's direct conversation, with the turn file and
/// the conversation id the harness's environment would carry.
fn held_turn(world: &World) -> (PathBuf, String) {
	world.dm("wait-file:tools");
	eventually("the conversation's turn file and ledger row", || {
		let file = std::fs::read_dir(world.rig.dir.join("turns"))
			.ok()?
			.flatten()
			.map(|entry| entry.path())
			.find(|path| path.extension().is_some_and(|extension| extension == "json"))?;
		let conversation = world.rig.ledger()["turns"][0]["asked"]["conversation"]
			.as_str()?
			.to_owned();
		Some((file, conversation))
	})
}

/// Let the held turn finish, through the directory its harness waits in.
fn release(world: &World) {
	let work = world.rig.dir.join("work");
	let held = std::fs::read_dir(&work)
		.unwrap()
		.flatten()
		.map(|entry| entry.path())
		.find(|path| path.join("waiting.marker").exists())
		.expect("a harness waits in a conversation directory");
	std::fs::write(held.join("release"), "").unwrap();
}

fn text(reply: &Value) -> &str {
	reply["content"][0]["text"].as_str().unwrap()
}

#[test]
fn a_conversation_agent_lists_and_calls_its_tools_in_its_own_conversation() {
	let world = World::new("bot-conversation-tools");
	let bot = world.serve();
	let (file, conversation) = held_turn(&world);
	let mut client = Client::start_in(&world.rig.dir, &file, &conversation);
	let listed = client.request("tools/list", json!({}));
	let names: Vec<_> = listed["tools"]
		.as_array()
		.unwrap()
		.iter()
		.map(|tool| tool["name"].as_str().unwrap())
		.collect();
	assert!(names.contains(&"say") && !names.contains(&"members"), "{names:?}");
	let said = client.request(
		"tools/call",
		json!({"name":"say","arguments":{"text":"said by a conversation tool"}}),
	);
	assert_eq!(said["isError"], false, "{said}");
	world.await_line("direct", "said by a conversation tool");
	let left_out = client.request("tools/call", json!({"name":"members","arguments":{}}));
	assert_eq!(left_out["isError"], true, "{left_out}");
	let refusal: Value = serde_json::from_str(text(&left_out)).unwrap();
	assert_eq!(refusal["error"]["class"], "invalid", "{refusal}");
	assert!(
		text(&left_out).contains("members is unavailable in this Rooms turn"),
		"{left_out}"
	);
	client.finish();
	release(&world);
	world.stopped(bot);
	world.finish();
}

/// A client that cancels the call that runs ends its wait. The bot fault
/// `hold-note` holds the call after its claim and before it sends, and
/// nothing here writes `note-go`, so the reply comes only because the cancel
/// ended the wait. The line was never sent, and the reply says the action is
/// not known to have posted.
#[test]
fn a_cancelled_tool_call_stops_waiting_and_answers_without_sending() {
	let world = World::new("bot-cancelled-tool");
	let bot = world.serve();
	let (file, conversation) = held_turn(&world);
	let mut client = Client::start_in_at(&world.rig.dir, &file, &conversation, "hold-note");
	client.request("tools/list", json!({}));
	let call = client.send(
		"tools/call",
		json!({"name":"say","arguments":{"text":"cancelled before it was said"}}),
	);
	eventually("the call to hold its claim", || {
		world.rig.dir.join("note-held").exists().then_some(())
	});
	client.notify("notifications/cancelled", json!({"requestId": call}));
	let answered = client.result(call);
	assert_eq!(answered["isError"], false, "{answered}");
	let line: Value = serde_json::from_str(text(&answered)).unwrap();
	assert_eq!(line["settling"], "bot", "the bot settles what the call left: {line}");
	client.finish();
	release(&world);
	world.stopped(bot);
	assert_eq!(
		world.count("direct", "cancelled before it was said"),
		0,
		"the cancelled call never sent"
	);
	world.finish();
}

/// A call whose turn file names another generation by the time it ends
/// answers that the turn changed in place of its result, which may belong to
/// another audience. The call is held after its claim, the turn file is given
/// a new generation, and the cancel ends the wait, so the reply is the one the
/// second read of the turn file decides.
#[test]
fn a_tool_call_that_outlives_its_turn_answers_that_the_turn_changed() {
	let world = World::new("bot-changed-tool");
	let bot = world.serve();
	let (file, conversation) = held_turn(&world);
	let mut client = Client::start_in_at(&world.rig.dir, &file, &conversation, "hold-note");
	client.request("tools/list", json!({}));
	let call = client.send(
		"tools/call",
		json!({"name":"say","arguments":{"text":"said as the turn changed"}}),
	);
	eventually("the call to hold its claim", || {
		world.rig.dir.join("note-held").exists().then_some(())
	});
	let listed = std::fs::read(&file).unwrap();
	let mut renewed: Value = serde_json::from_slice(&listed).unwrap();
	let generation = renewed["generation"].as_str().unwrap().to_owned();
	renewed["generation"] = json!(format!("{generation}-renewed"));
	let beside = file.with_extension("renewed");
	std::fs::write(&beside, renewed.to_string()).unwrap();
	std::fs::rename(&beside, &file).unwrap();
	client.notify("notifications/cancelled", json!({"requestId": call}));
	let answered = client.result(call);
	assert_eq!(answered["isError"], true, "{answered}");
	let refusal: Value = serde_json::from_str(text(&answered)).unwrap();
	assert_eq!(refusal["error"]["class"], "uncertain", "{refusal}");
	assert!(
		refusal["error"]["message"].as_str().unwrap().contains("may have acted"),
		"{refusal}"
	);
	std::fs::write(&beside, listed).unwrap();
	std::fs::rename(&beside, &file).unwrap();
	client.finish();
	release(&world);
	world.stopped(bot);
	assert_eq!(world.count("direct", "said as the turn changed"), 0);
	world.finish();
}

/// What a refusal for a missing `flag` of `verb` says.
fn missing(verb: &str, flag: &str) -> String {
	match (verb, flag) {
		("command", "arguments") => "needs the name of a session command".into(),
		_ => format!("--{flag}"),
	}
}

/// A value for `flag` that is present and well formed, whatever the session
/// makes of it.
fn given(verb: &str, flag: &str) -> Value {
	match (verb, flag) {
		("send", "file") => json!(["absent.txt"]),
		("command", "arguments") => json!(["noSuchCommand"]),
		("background", "command") => json!("true"),
		_ => json!("x"),
	}
}

#[test]
fn a_schema_requires_exactly_the_arguments_its_verb_enforces() {
	let world = World::new("bot-required-tools");
	let bot = world.serve();
	let (file, conversation) = held_turn(&world);
	let mut client = Client::start_in(&world.rig.dir, &file, &conversation);
	let listed = client.request("tools/list", json!({}));
	let mut checked = Vec::new();
	for tool in listed["tools"].as_array().unwrap() {
		let verb = tool["name"].as_str().unwrap();
		let required: Vec<&str> = tool["inputSchema"]["required"]
			.as_array()
			.unwrap()
			.iter()
			.map(|flag| flag.as_str().unwrap())
			.collect();
		let optional: Vec<&str> = tool["inputSchema"]["properties"]
			.as_object()
			.unwrap()
			.keys()
			.map(String::as_str)
			.filter(|flag| !required.contains(flag))
			.collect();
		let supplied: serde_json::Map<String, Value> = required
			.iter()
			.map(|flag| ((*flag).to_owned(), given(verb, flag)))
			.collect();
		let bare = client.request("tools/call", json!({"name":verb,"arguments":supplied}));
		for flag in &optional {
			let refused_for_it = bare["isError"] == true && text(&bare).contains(&format!("--{flag} is required"));
			assert!(
				!refused_for_it,
				"{verb} enforces {flag}, which its schema leaves optional: {bare}"
			);
		}
		if required.is_empty() {
			continue;
		}
		for left_out in &required {
			let arguments: serde_json::Map<String, Value> = required
				.iter()
				.filter(|flag| *flag != left_out)
				.map(|flag| ((*flag).to_owned(), given(verb, flag)))
				.collect();
			let refused = client.request("tools/call", json!({"name":verb,"arguments":arguments}));
			assert_eq!(refused["isError"], true, "{verb} without {left_out}: {refused}");
			assert!(
				text(&refused).contains(&missing(verb, left_out)),
				"{verb} without {left_out}: {refused}"
			);
		}
		let arguments: serde_json::Map<String, Value> = required
			.iter()
			.map(|flag| ((*flag).to_owned(), given(verb, flag)))
			.collect();
		let tried = client.request("tools/call", json!({"name":verb,"arguments":arguments}));
		for flag in &required {
			let refused_for_it = tried["isError"] == true && text(&tried).contains(&missing(verb, flag));
			assert!(!refused_for_it, "{verb} with every required argument: {tried}");
		}
		checked.push(verb.to_owned());
	}
	for verb in [
		"say",
		"send",
		"fetch",
		"command",
		"join",
		"remind",
		"cancel-reminder",
		"stop-background",
	] {
		assert!(
			checked.iter().any(|name| name == verb),
			"{verb} not checked: {checked:?}"
		);
	}
	client.finish();
	release(&world);
	world.stopped(bot);
	world.finish();
}
