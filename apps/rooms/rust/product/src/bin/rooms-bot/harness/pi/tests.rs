use super::*;
use crate::bot::harness::{
	Act, Prepare, Signal, Tool,
	lines::{prose, replay, words},
};
use serde_json::json;
use std::path::Path;

fn pi() -> Pi {
	Pi {
		rooms: super::super::mcp::Server::new(Path::new("/opt/glowcap")),
	}
}

const FIRST: &str = include_str!("../../../../../tests/bot_harness/pi/first.jsonl");
const RESUME: &str = include_str!("../../../../../tests/bot_harness/pi/resume.jsonl");
const DENIED: &str = include_str!("../../../../../tests/bot_harness/pi/denied.jsonl");
const FAIL_OAUTH: &str = include_str!("../../../../../tests/bot_harness/pi/fail-oauth.jsonl");
const FAIL_ENDPOINT: &str = include_str!("../../../../../tests/bot_harness/pi/fail-endpoint.jsonl");

const SESSION: &str = "01a1fcd4-8519-7681-b1e9-f3bdca4296f6";

fn turn(session: Option<&'static str>, extensions: Extensions) -> Invocation {
	pi().invocation(&Turn {
		prompt: "hello",
		system: "be brief",
		session,
		workdir: Path::new("/w/bot/work/c1"),
		home: Path::new("/w/bot/home"),
		inbox: None,
		state: Path::new("/w/bot/harness/pi/c1"),
		model: Some("example/example-model"),
		permission: Permission::Full,
		extensions,
	})
}

/// A turn runs the bot's own adapter with its Pi plug, which keeps the
/// conversation's sessions in its state directory and loads what the
/// operator installed only when asked. The session and the model travel in
/// the thread, never on a command line.
#[test]
fn a_turn_runs_the_bots_own_adapter_with_the_pi_plug() {
	for (extensions, named) in [(Extensions::None, "none"), (Extensions::Installed, "installed")] {
		let invocation = turn(Some(SESSION), extensions);
		assert_eq!(invocation.program, std::env::current_exe().unwrap());
		assert_eq!(
			words(&invocation),
			[
				"adapter",
				"pi",
				"--sessions",
				"/w/bot/harness/pi/c1",
				"--extensions",
				named,
				"--permission",
				"full",
				"--rooms-mcp",
			]
		);
		let [Prepare::Dir(dir), Prepare::File { at, contents }] = invocation.prepare.as_slice() else {
			panic!("the adapter prepares only the state directory and its private extension");
		};
		assert_eq!(dir, Path::new("/w/bot/harness/pi/c1"));
		assert_eq!(*at, dir.join(plug::ROOMS_EXTENSION));
		assert_eq!(contents, include_str!("../mcp/pi.js"));
		let (_, registration) = invocation
			.env
			.iter()
			.find(|(name, _)| name == "GLOWCAP_ROOMS_MCP")
			.expect("the registration travels in the environment");
		let registration: serde_json::Value = serde_json::from_str(registration.to_str().unwrap()).unwrap();
		assert_eq!(registration["name"], "glowcap_rooms");
		assert_eq!(registration["command"], "/opt/glowcap");
		assert_eq!(registration["args"], json!(["apps", "rooms", "bot", "mcp"]));
		assert_eq!(registration["isolated"], extensions == Extensions::None);
		assert_eq!(invocation.resume.as_deref(), Some(SESSION));
		let Stdin::Thread { prompt, mut thread } = invocation.stdin else {
			panic!("a turn holds a thread");
		};
		assert_eq!(prompt, "hello");
		let opened = thread.open("m1", &prompt);
		assert!(opened[0].contains("\"protocolVersion\":2"), "{opened:?}");
	}
}

/// A turn reads the subagent tool's tasks as handed to subagents, through
/// the plug's child sessions and the bot's client, as Pi's own reading did.
/// The turn names no model, because the recording's Pi offers none.
#[test]
fn a_turn_reads_the_subagent_tools_tasks_as_handed_over() {
	let invocation = pi().invocation(&Turn {
		prompt: "hello",
		system: "be brief",
		session: None,
		workdir: Path::new("/w/bot/work/c1"),
		home: Path::new("/w/bot/home"),
		inbox: None,
		state: Path::new("/w/bot/harness/pi/c1"),
		model: None,
		permission: Permission::Full,
		extensions: Extensions::Installed,
	});
	let Stdin::Thread { prompt, mut thread } = invocation.stdin else {
		panic!("a turn holds a thread");
	};
	let recording = [
		json!({"type": "session", "id": SESSION}),
		json!({"type": "agent_start"}),
		json!({"type": "tool_execution_start", "toolCallId": "k", "toolName": "subagent",
			"args": {"tasks": [{"agent": "scout", "task": "find it"}, {"agent": "worker", "task": "fix it"}]}}),
		json!({"type": "tool_execution_end", "toolCallId": "k",
			"result": {"content": [{"type": "text", "text": "fixed"}]}}),
	];
	let recording: Vec<String> = recording.iter().map(Value::to_string).collect();
	let read = crate::bot::adapter::replay::replay(thread.as_mut(), &prompt, &recording.join("\n"));
	let steps: Vec<&Act> = read
		.iter()
		.flatten()
		.filter_map(|signal| match signal {
			Signal::Step(step) => Some(&step.act),
			_ => None,
		})
		.collect();
	assert_eq!(
		steps,
		[
			&Act::Begin {
				key: "k".into(),
				tool: Tool::Agent {
					name: Some("scout, worker".into()),
					summary: None,
					task: "find it\n\nfix it".into(),
					steps_named: false,
				}
			},
			&Act::End {
				key: "k".into(),
				failed: false,
				result: "fixed".into(),
				cut: false
			}
		]
	);
}

#[test]
fn a_safe_run_and_a_home_that_is_not_text_are_refused_by_name() {
	assert!(pi().supports(Permission::Full, Path::new("/w/bot/home")).is_ok());
	let reason = pi().supports(Permission::Safe, Path::new("/w/bot/home")).unwrap_err();
	assert!(reason.contains("Pi") && reason.contains("--permission full"));
	use std::os::unix::ffi::OsStrExt;
	let binary = Path::new(std::ffi::OsStr::from_bytes(b"/bot/\xff"));
	assert!(pi().supports(Permission::Full, binary).is_err());
	assert!(pi().loads(Extensions::None).is_ok());
	assert!(pi().loads(Extensions::Installed).is_ok());
}

/// A check-in runs Pi alone, with no tools, session, or anything its
/// operator installed.
#[test]
fn a_check_in_runs_pi_with_nothing_but_the_model() {
	let invocation = super::super::ScheduledHarness::scheduled_invocation(
		&pi(),
		&Turn {
			prompt: "check",
			system: "be brief",
			session: Some(SESSION),
			workdir: Path::new("/w"),
			home: Path::new("/w/home"),
			inbox: None,
			state: Path::new("/w/state"),
			model: Some("example/example-model"),
			permission: Permission::Full,
			extensions: Extensions::Installed,
		},
	);
	assert_eq!(invocation.program, "pi");
	let words = words(&invocation);
	for off in [
		"--no-session",
		"--no-tools",
		"--no-extensions",
		"--no-skills",
		"--no-mcp",
		"--no-context-files",
	] {
		assert!(words.contains(&off.to_owned()), "{off}: {words:?}");
	}
	assert!(words.ends_with(&["--model".to_owned(), "example/example-model".to_owned()]));
	assert!(!words.contains(&SESSION.to_owned()));
	assert!(matches!(invocation.stdin, Stdin::Prompt(prompt) if prompt == "check"));
}

#[test]
fn text_deltas_stream_and_the_stopped_message_is_the_answer() {
	assert!(pi().text_is_delta());
	assert_eq!(
		replay(&pi(), FIRST),
		vec![prose("\n\npong"), Signal::Final("pong".into()), Signal::Answered(None)]
	);
	let resumed = replay(&pi(), RESUME);
	assert!(
		matches!(&resumed[..], [.., Signal::Final(text), Signal::Answered(None)] if !text.is_empty() && text == text.trim())
	);
}

/// A check-in has no tools, so a recorded tool use says nothing to it.
#[test]
fn a_check_in_reads_no_tool_use() {
	let signals = replay(&pi(), DENIED);
	assert!(
		!signals.iter().any(
			|signal| matches!(signal, Signal::Step(step) if !matches!(step.act, Act::Prose(_) | Act::Reasoning(_)))
		)
	);
	assert!(matches!(&signals[..], [.., Signal::Final(text), Signal::Answered(None)] if text.ends_with("Done.")));
}

#[test]
fn an_expired_sign_in_in_a_clean_exit_stream_is_an_auth_failure() {
	let signals = replay(&pi(), FAIL_OAUTH);
	assert!(
		matches!(&signals[..], [Signal::Failure(FailureKind::SignIn, text), Signal::Answered(None)] if text.contains("Invalid refresh token")),
		"{signals:?}"
	);
}

#[test]
fn retries_are_not_failures_until_the_last_one_gives_up() {
	let signals = replay(&pi(), FAIL_ENDPOINT);
	let failures: Vec<_> = signals
		.iter()
		.filter(|signal| matches!(signal, Signal::Failure(..)))
		.collect();
	// The final agent_end and the retry that gave up each report it once.
	assert_eq!(failures.len(), 2);
	assert!(
		failures
			.iter()
			.all(|signal| matches!(signal, Signal::Failure(FailureKind::Outage, text) if text.starts_with("500:")))
	);
	let retrying = r#"{"type":"agent_end","messages":[{"role":"assistant","stopReason":"error","errorMessage":"500: x"}],"willRetry":true}"#;
	assert!(pi().read(retrying).is_empty());
}

#[test]
fn an_aborted_run_and_noise_lines() {
	assert!(matches!(
		pi().read(r#"{"type":"agent_settled","aborted":true}"#)[..],
		[Signal::Failure(FailureKind::Crash, _), Signal::Answered(None)]
	));
	for line in [
		"",
		"nope",
		"[]",
		r#"{"type":"message_start","message":{"role":"system"}}"#,
		r#"{"type":"session","id":"01a1fcd4-8519-7681-b1e9-f3bdca4296f6"}"#,
		r#"{"type":"queue_update","steering":["x"],"followUp":[]}"#,
		r#"{"type":"tool_execution_start","toolCallId":"k","toolName":"bash","args":{"command":"ls"}}"#,
	] {
		assert!(pi().read(line).is_empty(), "{line}");
	}
}

#[test]
fn an_exit_is_classified_from_its_status_and_stderr() {
	let exit = |code, tail| pi().exit(code, tail).map(|(kind, _)| kind);
	assert_eq!(exit(Some(0), ""), None);
	assert_eq!(
		exit(Some(1), "No API key found for openai.\n\nUse /login"),
		Some(FailureKind::SignIn)
	);
	assert_eq!(
		exit(
			Some(1),
			"Error: Model \"nope-model\" not found. Use --list-models to see available models."
		),
		Some(FailureKind::Declined)
	);
	assert_eq!(
		exit(Some(1), "Error: Unknown provider \"x\"."),
		Some(FailureKind::Declined)
	);
	assert_eq!(
		exit(Some(1), "No session found matching '00000000-dead-beef'"),
		Some(FailureKind::Crash),
		"a session pi no longer has is a lost session, so the turn starts a fresh one"
	);
	assert_eq!(exit(Some(143), ""), Some(FailureKind::Crash));
	assert_eq!(exit(None, ""), Some(FailureKind::Crash));
}
