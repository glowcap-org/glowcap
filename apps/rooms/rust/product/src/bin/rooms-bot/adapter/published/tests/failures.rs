//! How the relay names the class of a prompt or a turn the adapter failed
//! with an internal error, by the launch's `failures`, and how the client
//! reads that class.
use super::*;
use crate::bot::adapter::{Options, claude, codex};
use crate::bot::harness::{Extensions, FailureKind, Permission, acp};

/// Three turns `claude-agent-acp` 0.117.1 failed, recorded through the bot's
/// relay while a stand-in model provider refused each request, with 400,
/// 429, and 529 in that order.
const FAILED_TURNS: &str =
	include_str!("../../../../../../tests/bot_harness/acp/claude-agent-acp-0.117.1.failed-turns.jsonl");

/// The failed turns `codex-acp` 2.15.0 recorded through the bot's relay
/// while a stand-in model service refused each request.
const CODEX_FAILED_TURNS: &str =
	include_str!("../../../../../../tests/bot_harness/acp/codex-acp-2.15.0.failed-turns.jsonl");

/// The relay of Claude Code's adapter for a full run, with its session open.
fn claude() -> Published {
	let options = Options {
		permission: Permission::Full,
		extensions: Extensions::Installed,
		sessions: None,
		home: None,
		glowcap: None,
		inbox: None,
		check_in: false,
	};
	launched(claude::launch(&options).unwrap(), offering()).0
}

/// The relay of Codex's adapter for a full run, with its session open in
/// the mode the launch asks for.
fn codex() -> Published {
	let options = Options {
		permission: Permission::Full,
		extensions: Extensions::Installed,
		..Options::default()
	};
	let launch = codex::launch(&options, None).unwrap();
	let mode = launch.mode;
	let mut plug = Published::new(Ok(launch));
	plug.start(&open(None, json!([]))).unwrap();
	read(&mut plug, answer(0, offering()));
	let session = json!({"sessionId": SESSION, "configOptions": [{"configId": "mode", "currentValue": mode}]});
	let opened = read(&mut plug, answer(1, session)).events;
	assert!(matches!(opened[..], [Event::Opened { .. }]), "{opened:?}");
	plug
}

/// The class the client reads from the error an idle state carries.
fn turn_failure(out: &Out) -> (Value, FailureKind) {
	let [Event::State(update)] = &out.events[..] else {
		panic!("not one state: {:?}", out.events);
	};
	let error = &update["error"];
	(error["data"]["kind"].clone(), acp::refusal_kind(&rpc::refusal(error)))
}

/// Each recorded failed turn reaches the client with the class Claude Code's
/// `errorKind` names: an unknown error and a server error are outages, and a
/// rate limit is a usage limit.
#[test]
fn recorded_failed_turns_reach_the_client_with_their_class() {
	let mut classes = Vec::new();
	for line in FAILED_TURNS.lines() {
		let mut plug = claude();
		let mut recorded: Value = serde_json::from_str(line).unwrap();
		// Each recording opened a session of its own, and this relay holds the
		// session the test opened.
		recorded["params"]["sessionId"] = json!(SESSION);
		classes.push(turn_failure(&plug.read(&recorded.to_string())));
	}
	assert_eq!(
		classes,
		[
			(json!("provider_error"), FailureKind::Outage),
			(json!("rate_limited"), FailureKind::UsageLimit),
			(json!("provider_error"), FailureKind::Outage),
		]
	);
}

/// Each failed turn recorded from Codex's adapter, whose internal errors
/// carry no `data`, reaches the client with the class Codex's module reads
/// from its message.
#[test]
fn recorded_codex_failed_turns_reach_the_client_with_their_class() {
	let mut classes = Vec::new();
	for line in CODEX_FAILED_TURNS.lines() {
		let mut plug = codex();
		let mut recorded: Value = serde_json::from_str(line).unwrap();
		recorded["params"]["sessionId"] = json!(SESSION);
		classes.push(turn_failure(&plug.read(&recorded.to_string())));
	}
	assert_eq!(
		classes,
		[
			(json!("rate_limited"), FailureKind::UsageLimit),
			(json!("overloaded"), FailureKind::Outage),
			(json!("overloaded"), FailureKind::Outage),
			(Value::Null, FailureKind::Crash),
			(json!("policy"), FailureKind::Declined),
			(Value::Null, FailureKind::SignIn),
			(json!("connection"), FailureKind::Outage),
		]
	);
}

/// A prompt the adapter refuses with an internal error carries the class its
/// `errorKind` names. Over ACP v1 the adapter answers a failed prompt with
/// the error it ends a failed v2 turn with (`turnErrorData` in its source).
#[test]
fn a_refused_prompt_names_its_class() {
	let kinds = [
		("rate_limit", FailureKind::UsageLimit),
		("overloaded", FailureKind::Outage),
		("model_not_found", FailureKind::Declined),
	];
	for (error_kind, read_as) in kinds {
		let mut plug = claude();
		plug.prompt(7, "x");
		let error = json!({"jsonrpc": "2.0", "id": 2,
			"error": {"code": rpc::INTERNAL_ERROR, "message": "m", "data": {"errorKind": error_kind}}});
		let out = read(&mut plug, error);
		let [Event::Refused(7, refusal)] = &out.events[..] else {
			panic!("not one refusal: {:?}", out.events);
		};
		assert_eq!(acp::refusal_kind(refusal), read_as, "{error_kind}");
	}
}

/// Only an internal error gains a class, and only from an `errorKind`: a
/// sign-in and a used-up quota name theirs by their code, an internal error
/// with no `errorKind` stays a crash, and a launch with no `failures` reads
/// none.
#[test]
fn only_an_internal_error_with_an_error_kind_gains_a_class() {
	let failed = |error: Value| {
		update(
			SESSION,
			json!({"sessionUpdate": "state_update", "state": "idle", "stopReason": "error", "error": error}),
		)
	};
	let rate_limit = json!({"errorKind": "rate_limit"});
	let errors = [
		(
			json!({"code": rpc::AUTH_REQUIRED, "message": "m", "data": rate_limit}),
			FailureKind::SignIn,
		),
		(
			json!({"code": rpc::QUOTA_EXCEEDED, "message": "m", "data": rate_limit}),
			FailureKind::UsageLimit,
		),
		(json!({"code": rpc::INTERNAL_ERROR, "message": "m"}), FailureKind::Crash),
		(
			json!({"code": rpc::INTERNAL_ERROR, "message": "m", "data": {}}),
			FailureKind::Crash,
		),
	];
	for (error, read_as) in errors {
		let class = turn_failure(&read(&mut claude(), failed(error.clone())));
		assert_eq!(class, (Value::Null, read_as), "{error}");
	}
	let internal = json!({"code": rpc::INTERNAL_ERROR, "message": "m", "data": rate_limit});
	let class = turn_failure(&read(&mut opened(), failed(internal)));
	assert_eq!(class, (Value::Null, FailureKind::Crash));
}
