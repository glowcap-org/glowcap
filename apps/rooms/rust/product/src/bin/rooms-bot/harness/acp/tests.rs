//! What the client of an ACP adapter runs, refuses, and opens with.
use super::*;
use crate::bot::harness::{Extensions, FailureKind, Harness, Permission, lookup};
use serde_json::Value;
use std::path::PathBuf;

fn turn<'a>(workdir: &'a Path, session: Option<&'a str>) -> Turn<'a> {
	Turn {
		prompt: "hello",
		system: "Be brief.",
		session: session.map(|id| crate::bot::harness::Resume {
			id: id.into(),
			chosen: crate::bot::harness::Chosen::default(),
		}),
		workdir,
		home: Path::new("/bot/home"),
		inbox: None,
		state: Path::new("/bot/harness/x"),
		model: None,
		permission: Permission::Full,
		extensions: Extensions::Installed,
		check_in: false,
	}
}

#[test]
fn an_adapter_runs_bare_and_opens_with_initialize() {
	let workdir = PathBuf::from("/bot/work/x");
	let invocation = FakeAcp.invocation(&turn(&workdir, Some("sess_01")));
	assert_eq!(invocation.program, FakeAcp.program());
	assert!(invocation.args.is_empty() && invocation.env.is_empty() && invocation.prepare.is_empty());
	assert_eq!(
		invocation.resume.as_deref(),
		Some("sess_01"),
		"the stored session is asked for as kept"
	);
	let Stdin::Thread { prompt, mut thread } = invocation.stdin else {
		panic!("an adapter holds a thread");
	};
	assert_eq!(prompt, "hello");
	let opened = thread.open("m1", &prompt);
	assert!(opened[0].contains("\"method\":\"initialize\""), "{opened:?}");
}

#[test]
fn the_stand_in_loads_what_its_home_installs_and_takes_its_working_directory_as_text() {
	let home = Path::new("/bot/home");
	assert!(FakeAcp.supports(Permission::Safe, Extensions::Installed, home).is_ok());
	assert!(FakeAcp.supports(Permission::Full, Extensions::None, home).is_err());
	use std::os::unix::ffi::OsStrExt;
	let binary = Path::new(std::ffi::OsStr::from_bytes(b"/bot/\xff"));
	assert!(
		FakeAcp
			.supports(Permission::Full, Extensions::Installed, binary)
			.is_err()
	);
}

#[test]
fn a_line_read_apart_from_the_thread_says_nothing_and_an_exit_fails_only_by_its_status() {
	let update = r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"late"}}}}"#;
	assert_eq!(FakeAcp.read(update), []);
	assert!(FakeAcp.text_is_delta());
	let exit = FakeAcp.exit();
	assert_eq!(exit(Some(0), "noise"), None);
	assert!(matches!(exit(Some(1), "boom"), Some((FailureKind::Crash, _))));
	assert!(matches!(exit(None, ""), Some((FailureKind::Crash, _))));
}

/// A refused turn fails by the class its error names, from the error
/// classification proposal, and by its code when it names none. A missing
/// sign-in outranks the class.
#[test]
fn a_refused_turn_fails_by_its_class() {
	let kind = |code: i64, class: Option<&str>| {
		let refusal = rpc::Refusal::new(code, "x");
		run::refusal_kind(&class.map_or(refusal.clone(), |class| refusal.of_kind(class)))
	};
	assert_eq!(kind(rpc::INTERNAL_ERROR, Some("rate_limited")), FailureKind::UsageLimit);
	assert_eq!(kind(rpc::INTERNAL_ERROR, Some("overloaded")), FailureKind::Outage);
	assert_eq!(
		kind(rpc::INTERNAL_ERROR, Some("context_window_exceeded")),
		FailureKind::Declined
	);
	assert_eq!(kind(rpc::AUTH_REQUIRED, Some("rate_limited")), FailureKind::SignIn);
	assert_eq!(kind(rpc::INTERNAL_ERROR, Some("internal")), FailureKind::Crash);
	assert_eq!(kind(rpc::UNSUPPORTED_VERSION, None), FailureKind::Declined);
	assert_eq!(kind(rpc::QUOTA_EXCEEDED, None), FailureKind::UsageLimit);
}

/// Recorded from `codex-acp` 2.15.0 on an account with no credit left: the
/// work ends with the quota error, which names no class and is a usage
/// limit by its code.
#[test]
fn an_account_out_of_credit_is_a_usage_limit() {
	let frame: serde_json::Value = serde_json::from_str(include_str!(
		"../../../../../tests/bot_harness/acp/codex-acp-2.15.0.out-of-credit.jsonl"
	))
	.unwrap();
	let update = &frame["params"]["update"];
	assert_eq!(update["stopReason"], "error");
	let refusal = rpc::refusal(&update["error"]);
	assert_eq!(refusal.kind, None);
	assert_eq!(run::refusal_kind(&refusal), FailureKind::UsageLimit);
}

/// An initialize answer that offers stdio servers and a system prompt of
/// either mode.
fn initialized() -> String {
	serde_json::json!({"jsonrpc": "2.0", "id": 0, "result": {"protocolVersion": 2,
		"capabilities": {"session": {"systemPrompt": {"mode": {"override": {}}}, "mcp": {"stdio": {}}}}}})
	.to_string()
}

/// Every agent runs through the bot's own adapter, by the plug of its name,
/// and a full run's session opens with the Rooms server once that adapter
/// offers stdio servers, with the bot's system prompt after the agent's own.
#[test]
fn a_turn_opens_with_the_rooms_server_and_the_system_prompt_appended() {
	let workdir = PathBuf::from("/bot/work/x");
	for name in ["claude", "codex", "pi"] {
		let harness = lookup(name, Path::new("/bin/glowcap")).unwrap();
		let invocation = harness.invocation(&turn(&workdir, None));
		let Stdin::Thread { prompt, mut thread } = invocation.stdin else {
			panic!("an adapter holds a thread");
		};
		thread.open("m1", &prompt);
		let opening = thread.read(&initialized()).lines;
		let opening: Value = serde_json::from_str(&opening[0]).unwrap_or_else(|error| panic!("{name}: {error}"));
		assert_eq!(opening["method"], "session/new", "{name}");
		assert_eq!(opening["params"]["mcpServers"][0]["command"], "/bin/glowcap", "{name}");
		assert_eq!(opening["params"]["systemPrompt"]["mode"], "append", "{name}");
	}
}

/// A check-in's session opens with no Rooms server, and its system prompt
/// replaces the agent's own. An adapter that cannot replace it is refused.
#[test]
fn a_check_in_opens_with_no_server_and_its_system_prompt_in_place_of_the_agents() {
	let workdir = PathBuf::from("/bot/work/x");
	let check_in = Turn {
		check_in: true,
		..turn(&workdir, None)
	};
	let harness = lookup("claude", Path::new("/bin/glowcap")).unwrap();
	let Stdin::Thread { prompt, mut thread } = harness.invocation(&check_in).stdin else {
		panic!("a check-in holds a thread");
	};
	thread.open("m1", &prompt);
	let opening = thread.read(&initialized()).lines;
	let opening: Value = serde_json::from_str(&opening[0]).unwrap();
	assert_eq!(opening["params"]["mcpServers"], serde_json::json!([]));
	assert_eq!(opening["params"]["systemPrompt"]["mode"], "override");
	let Stdin::Thread { prompt, mut thread } = harness.invocation(&check_in).stdin else {
		panic!("a check-in holds a thread");
	};
	thread.open("m1", &prompt);
	let appends_only = serde_json::json!({"jsonrpc": "2.0", "id": 0, "result": {"protocolVersion": 2,
		"capabilities": {"session": {"systemPrompt": {}}}}});
	let read = thread.read(&appends_only.to_string());
	assert!(
		read.lines.iter().all(|line| !line.contains("session/new")),
		"{:?}",
		read.lines
	);
	assert!(
		read.signals.iter().any(|signal| matches!(
			signal,
			crate::bot::harness::Signal::Failure(FailureKind::Declined, detail) if detail == handshake::NO_SYSTEM_OVERRIDE
		)),
		"{:?}",
		read.signals
	);
}
