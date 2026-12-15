//! A session opened and a turn run by `codex-acp` 2.15.0, relayed as the
//! Codex plug's launch sets it up.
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
/// Codex's answer to `session/new`, which names the commands it offers.
const OPENED: &str = include_str!("../../../../../../tests/bot_harness/acp/codex-acp-2.15.0.opened.jsonl");

/// Codex's launch for a full run that loads what its operator installed.
fn launch() -> Launch {
	let options = Options {
		permission: Permission::Full,
		extensions: Extensions::Installed,
		..Options::default()
	};
	codex::launch(&options, None).unwrap()
}

/// A relay of `launch` that asked to open a session once Codex gave its
/// recorded `initialize` answer.
fn initialized(launch: Launch) -> Published {
	let mut plug = Published::new(Ok(launch));
	plug.start(&open(None, json!([{"name": "rooms"}]))).unwrap();
	let (_, recorded) = opening::RECORDED
		.into_iter()
		.find(|(program, _)| *program == codex::PROGRAM)
		.unwrap();
	let initialized: Value = serde_json::from_str(recorded).unwrap();
	read(&mut plug, answer(0, initialized["result"].clone()));
	plug
}

/// A relay of Codex's launch with its session open.
fn codex() -> Published {
	let launch = launch();
	let mode = json!({"configId": "mode", "name": "Mode", "type": "select", "currentValue": launch.mode,
		"options": [{"value": launch.mode, "name": "Full access"}]});
	let mut plug = initialized(launch);
	let opened = read(
		&mut plug,
		answer(1, json!({"sessionId": RECORDED_SESSION, "configOptions": [mode]})),
	);
	assert_eq!(
		opened.events,
		[Event::Opened {
			session: RECORDED_SESSION.into(),
			options: json!([]),
			commands: None,
		}]
	);
	plug
}

/// Codex names the commands it offers only in its answer that opens the
/// session, and the relay hands them on in the session's opening as Codex
/// wrote them. A confined launch hands on none.
#[test]
fn the_commands_codex_names_as_it_opens_pass_on_unless_the_launch_is_confined() {
	let recorded: Value = serde_json::from_str(OPENED).unwrap();
	let offered = &recorded["result"]["availableCommands"];
	let names: Vec<&str> = offered
		.as_array()
		.into_iter()
		.flatten()
		.filter_map(|command| command["name"].as_str())
		.collect();
	assert_eq!(names.first(), Some(&"plan"));
	assert_eq!(names.last(), Some(&"$skill-installer"));
	for confined in [false, true] {
		let mut plug = initialized(Launch { confined, ..launch() });
		let opened = plug.read(OPENED.trim_end());
		let [Event::Opened { commands, .. }] = opened.events.as_slice() else {
			panic!("{confined}: {opened:?}");
		};
		let expected = (!confined).then(|| offered.clone());
		assert_eq!(commands, &expected, "{confined}");
	}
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
/// work, which goes running once and idle once. What Codex writes before the
/// first echo follows the first prompt's taking. The command is a tool call
/// that starts and completes, and the answer arrives once. Codex's
/// `session_info_update`, `cursor_update`, and `terminal_update` pass on as
/// Codex wrote them and in its order, as every update but an echo and a
/// state does.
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

	let (mut told, mut written, mut passed) = (Vec::new(), Vec::new(), Vec::new());
	for (at, line) in TURN.lines().enumerate() {
		let recorded: Value = serde_json::from_str(line).unwrap();
		let update = &recorded["params"]["update"];
		if !matches!(
			update["sessionUpdate"].as_str(),
			None | Some("user_message_chunk" | "state_update")
		) {
			written.push(update.clone());
		}
		let out = plug.read(line);
		assert!(out.lines.is_empty(), "line {at}: {out:?}");
		passed.extend(out.events.iter().filter_map(|event| match event {
			Event::Update(update) => Some(update.clone()),
			_ => None,
		}));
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
			"taken 7",
			"state running",
			"session_info_update",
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
	assert_eq!(passed, written, "the other updates pass on as Codex wrote them");
}
