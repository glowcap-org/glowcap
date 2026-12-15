//! A turn recorded from `codex-acp` 2.15.0, relayed as the Codex plug's
//! launch sets it up.
use super::*;
use crate::bot::adapter::{Options, codex};
use crate::bot::harness::{Extensions, Permission};

/// What the adapter wrote for one turn, in order, with a stand-in model
/// service. Codex ran `sleep 12`, the client sent a second prompt while the
/// command ran, and the one answer took both prompts in.
const TURN: &str = include_str!("../../../../../../tests/bot_harness/acp/codex-acp-2.15.0.steered-turn.jsonl");
/// The session the recorded turn ran in.
const RECORDED_SESSION: &str = "01a2772f-83e0-73c3-a961-8b27c11db5fb";
/// The second prompt, sent while the command ran.
const SECOND: &str = "When that finishes, also add the word BANANA at the very end of your reply.";

/// A relay of Codex's launch for a full run that loads what its operator
/// installed, opened with Codex's recorded `initialize` answer.
fn codex() -> Published {
	let options = Options {
		permission: Permission::Full,
		extensions: Extensions::Installed,
		..Options::default()
	};
	let launch = codex::launch(&options, None).unwrap();
	let mode = json!({"configId": "mode", "name": "Mode", "type": "select", "currentValue": launch.mode,
		"options": [{"value": launch.mode, "name": "Full access"}]});
	let mut plug = Published::new(Ok(launch));
	plug.start(&open(None, json!([{"name": "rooms"}]))).unwrap();
	let (_, recorded) = opening::RECORDED
		.into_iter()
		.find(|(program, _)| *program == codex::PROGRAM)
		.unwrap();
	let initialized: Value = serde_json::from_str(recorded).unwrap();
	read(&mut plug, answer(0, initialized["result"].clone()));
	let opened = read(
		&mut plug,
		answer(1, json!({"sessionId": RECORDED_SESSION, "configOptions": [mode]})),
	);
	assert_eq!(
		opened.events,
		[Event::Opened {
			session: RECORDED_SESSION.into(),
			options: json!([])
		}]
	);
	plug
}

/// What `event` says, in a word or two: a prompt taken, a state, or an
/// update by its kind, with a tool call's status and a message's text.
fn said(event: &Event) -> String {
	match event {
		Event::Taken(token) => format!("taken {token}"),
		Event::State(state) => format!("state {}", state["state"].as_str().unwrap_or_default()),
		Event::Update(update) => {
			let kind = update["sessionUpdate"].as_str().unwrap_or_default();
			match kind {
				"tool_call_update" => format!("{kind} {}", update["status"].as_str().unwrap_or_default()),
				"agent_message_chunk" => format!("{kind} {}", update["content"]["text"].as_str().unwrap_or_default()),
				_ => kind.to_owned(),
			}
		}
		other => panic!("{other:?}"),
	}
}

/// The relay replays the recorded turn. Each prompt is taken from its own
/// echo, the second one sent while the command runs and taken into the same
/// work, which goes running once and idle once. The command is a tool call
/// that starts and completes, and the answer arrives once. Codex's
/// `session_info_update`, `cursor_update`, and `terminal_update` pass on as
/// Codex wrote them, as every update but an echo, a state, and the settings
/// does.
#[test]
fn a_recorded_codex_turn_takes_a_prompt_sent_while_its_command_runs_into_the_same_work() {
	let mut plug = codex();
	// The recorded answers name requests 3 and 4, so one request of the
	// client's came before the first prompt. A setting change takes id 2.
	let set = parsed(&plug.set(1, "model", &json!("stub-model")).unwrap().lines);
	assert_eq!(set[0]["id"], 2);
	read(&mut plug, answer(2, json!({})));
	let first = parsed(
		&plug
			.prompt(7, "Run the shell command `sleep 12` and then reply with exactly: SLEPT")
			.lines,
	);
	assert_eq!(first[0]["id"], 3);

	let mut told = Vec::new();
	for (at, line) in TURN.lines().enumerate() {
		let recorded: Value = serde_json::from_str(line).unwrap();
		let out = plug.read(line);
		assert!(out.lines.is_empty(), "line {at}: {out:?}");
		for event in &out.events {
			if let Event::Update(update) = event {
				assert_eq!(update, &recorded["params"]["update"], "line {at} passes on as written");
			}
		}
		told.extend(out.events.iter().map(said));
		if told.last().is_some_and(|said| said == "tool_call_update in_progress") {
			let second = parsed(&plug.prompt(8, SECOND).lines);
			assert_eq!(second[0]["id"], 4);
			assert_eq!(
				second[0]["params"].get("delivery"),
				None,
				"Codex offers no prompt delivery, so the prompt goes plain"
			);
		}
	}
	assert_eq!(
		told,
		[
			"state running",
			"session_info_update",
			"taken 7",
			"cursor_update",
			"terminal_update",
			"tool_call_update in_progress",
			"terminal_update",
			"tool_call_update completed",
			"usage_update",
			"taken 8",
			"agent_message_chunk SLEPT BANANA",
			"usage_update",
			"session_info_update",
			"cursor_update",
			"state idle",
		]
	);
}
