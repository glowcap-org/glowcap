//! What an ACP adapter row runs, refuses, and reads on its own.
use super::*;
use run::testing::{Run, setup};
use serde_json::Value;
use std::path::PathBuf;

fn turn<'a>(workdir: &'a Path, session: Option<&'a str>) -> Turn<'a> {
	Turn {
		prompt: "hello",
		system: "Be brief.",
		session,
		workdir,
		home: Path::new("/bot/home"),
		inbox: None,
		state: Path::new("/bot/harness/x"),
		model: None,
		permission: Permission::Full,
		extensions: Extensions::Installed,
	}
}

#[test]
fn an_adapter_runs_bare_and_opens_with_initialize() {
	let workdir = PathBuf::from("/bot/work/x");
	let invocation = CLAUDE.invocation(&turn(&workdir, None));
	assert_eq!(invocation.program, "claude-agent-acp");
	assert!(invocation.args.is_empty() && invocation.env.is_empty() && invocation.prepare.is_empty());
	let Stdin::Thread { prompt, mut thread } = invocation.stdin else {
		panic!("an adapter holds a thread");
	};
	assert_eq!(prompt, "hello");
	let opened = thread.open("m1", &prompt);
	assert!(opened[0].contains("\"method\":\"initialize\""), "{opened:?}");
}

#[test]
fn the_stored_session_is_asked_for_as_the_runner_kept_it() {
	let workdir = PathBuf::from("/w");
	assert_eq!(
		CODEX.invocation(&turn(&workdir, Some("sess_01"))).resume.as_deref(),
		Some("sess_01")
	);
	assert_eq!(CODEX.invocation(&turn(&workdir, None)).resume, None);
}

#[test]
fn a_safe_run_of_an_agent_that_reads_without_asking_a_bare_agent_and_a_home_that_is_not_text_are_refused() {
	let home = Path::new("/bot/home");
	assert!(CLAUDE.supports(Permission::Full, home).is_ok());
	for unconfined in [CLAUDE, CODEX] {
		let refused = unconfined.supports(Permission::Safe, home).unwrap_err();
		assert!(refused.contains(unconfined.name), "{refused}");
	}
	assert!(
		FAKE.supports(Permission::Safe, home).is_ok(),
		"an agent that asks first can be held"
	);
	assert!(CODEX.loads(Extensions::Installed).is_ok());
	assert!(CODEX.loads(Extensions::None).is_err());
	use std::os::unix::ffi::OsStrExt;
	let binary = Path::new(std::ffi::OsStr::from_bytes(b"/bot/\xff"));
	assert!(CLAUDE.supports(Permission::Full, binary).is_err());
}

#[test]
fn a_line_read_apart_from_the_thread_says_nothing() {
	let update = r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"late"}}}}"#;
	assert_eq!(CLAUDE.read(update), []);
	assert!(CLAUDE.text_is_delta());
}

#[test]
fn an_exit_is_a_failure_only_by_its_status() {
	assert_eq!(CODEX.exit(Some(0), "noise"), None);
	assert!(matches!(CODEX.exit(Some(1), "boom"), Some((FailureKind::Crash, _))));
	assert!(matches!(CODEX.exit(None, ""), Some((FailureKind::Crash, _))));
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
}

/// Each pinned adapter's answer to `initialize`, recorded offline.
const RECORDED: [(Acp, &str); 2] = [
	(
		CLAUDE,
		include_str!("../../../../../tests/bot_harness/acp/claude-agent-acp-0.113.0.initialize.jsonl"),
	),
	(
		CODEX,
		include_str!("../../../../../tests/bot_harness/acp/codex-acp-2.12.1.initialize.jsonl"),
	),
];

/// A pinned adapter takes the bot's instructions, and its entry says it
/// steers a busy prompt because its answer advertises no prompt delivery.
#[test]
fn each_pinned_adapter_opens_a_session_with_the_instructions_and_steers_a_busy_prompt() {
	for (adapter, recorded) in RECORDED {
		let answer: Value = serde_json::from_str(recorded).unwrap_or_else(|error| panic!("{}: {error}", adapter.name));
		let delivery = answer.pointer("/result/capabilities/session/prompt/delivery/steer");
		assert!(adapter.steers_busy && delivery.is_none(), "{}", adapter.name);
		let (mut run, _) = Run::open(setup());
		let (signals, lines) = run.respond(0, answer["result"].clone());
		assert_eq!(signals, [], "{}", adapter.name);
		assert_eq!(lines[0]["method"], "session/new", "{}", adapter.name);
		assert_eq!(lines[0]["params"]["systemPrompt"]["mode"], "append", "{}", adapter.name);
	}
}
