use super::*;

#[test]
fn a_failure_names_its_class_only_when_pi_said_it() {
	let class = |message: &str| {
		let refusal = failure(message);
		(refusal.code, refusal.kind)
	};
	let kind = |name: &str| (rpc::INTERNAL_ERROR, Some(name.to_owned()));
	assert_eq!(class("429: slow down"), kind("rate_limited"));
	assert_eq!(class("529: busy"), kind("overloaded"));
	assert_eq!(class("500: down"), kind("provider_error"));
	assert_eq!(class("401: no"), (rpc::AUTH_REQUIRED, None));
	assert_eq!(class("No API key found for example."), (rpc::AUTH_REQUIRED, None));
	assert_eq!(
		class("OAuth refresh failed: Invalid refresh token"),
		(rpc::AUTH_REQUIRED, None)
	);
	assert_eq!(
		class("something went wrong with key sk-123"),
		(rpc::INTERNAL_ERROR, None)
	);
	assert_eq!(class("404: gone"), (rpc::INTERNAL_ERROR, None));
}

#[test]
fn a_run_that_will_retry_has_not_failed() {
	let line = |retry: bool| {
		serde_json::json!({"type": "agent_end", "willRetry": retry,
			"messages": [{"role": "user"}, {"role": "assistant", "stopReason": "error", "errorMessage": "500: x"}]})
	};
	assert_eq!(ended(&line(true)), None);
	assert_eq!(
		ended(&line(false)).and_then(|refusal| refusal.kind),
		Some("provider_error".into())
	);
	let stopped = serde_json::json!({"type": "agent_end", "messages": [{"role": "assistant", "stopReason": "stop"}]});
	assert_eq!(ended(&stopped), None);
}

#[test]
fn only_an_assistant_message_that_ended_in_error_failed() {
	let line = |role: &str, stop: &str| {
		serde_json::json!({"type": "message_end",
			"message": {"role": role, "stopReason": stop, "errorMessage": "500: x"}})
	};
	assert_eq!(
		failed(&line("assistant", "error")).and_then(|refusal| refusal.kind),
		Some("provider_error".into())
	);
	assert_eq!(failed(&line("assistant", "stop")), None);
	assert_eq!(failed(&line("toolResult", "error")), None);
}

#[test]
fn an_exit_names_a_missing_key_and_an_unknown_model() {
	assert_eq!(exited(Some(1), "No API key found for openai.").code, rpc::AUTH_REQUIRED);
	let unknown = exited(Some(1), "Error: Model \"nope\" not found.");
	assert_eq!(unknown.kind.as_deref(), Some("invalid_request"));
	assert_eq!(
		exited(Some(1), "Error: Unknown provider \"x\".").kind.as_deref(),
		Some("invalid_request")
	);
	let lost = exited(Some(1), "No session found matching '00000000-dead-beef'");
	assert_eq!((lost.code, lost.kind), (rpc::INTERNAL_ERROR, None));
}

fn dirs() -> Dirs {
	Dirs {
		cwd: "/w".into(),
		home: None,
	}
}

fn start(name: &str, args: Value) -> Began {
	let line = json!({"type": "tool_execution_start", "toolCallId": "k", "toolName": name, "args": args});
	began(&line, &dirs()).unwrap()
}

/// Each of Pi's own tools reads as the kind ACP names, with its subject as
/// the title and its file named absolute. A tool this plug has not
/// recorded, or an input without its subject, keeps the tool's name.
#[test]
fn a_tool_use_is_a_tool_call_of_its_kind() {
	let began = |name: &str, args: Value| start(name, args).updates.pop().unwrap();
	let read = began("read", json!({"path": "a.rs"}));
	assert_eq!(
		(&read["kind"], &read["title"], &read["locations"]),
		(&json!("read"), &json!("a.rs"), &json!([{"path": "/w/a.rs"}]))
	);
	assert_eq!(
		began("read", json!({"path": "/etc/x"}))["locations"],
		json!([{"path": "/etc/x"}])
	);
	assert_eq!(began("bash", json!({"command": "ls"}))["kind"], "execute");
	assert_eq!(began("grep", json!({"pattern": "x"}))["title"], "x");
	assert_eq!(began("find", json!({"pattern": "*.rs"}))["kind"], "search");
	let write = began("write", json!({"path": "a", "content": "b"}));
	assert_eq!(
		(&write["kind"], write.get("content")),
		(&json!("edit"), None),
		"a write says nothing of the file it replaced"
	);
	let edit = began(
		"edit",
		json!({"path": "a", "edits": [{"oldText": "b", "newText": "c"}]}),
	);
	assert_eq!(edit["kind"], "edit");
	assert_eq!(edit.get("content"), None, "an edit's diff comes with its end");
	for (name, args) in [
		("ls", json!({"path": "."})),
		("bash", json!({"command": 7})),
		("subagent", json!({"agent": "scout"})),
	] {
		let other = began(name, args.clone());
		assert_eq!(
			(&other["kind"], &other["title"], &other["rawInput"]),
			(&json!("other"), &json!(name), &args)
		);
	}
	let nameless = json!({"type": "tool_execution_start", "toolName": "bash"});
	assert!(super::began(&nameless, &dirs()).is_none());
	let ended = finished(
		&json!({"toolCallId": "k", "isError": true, "result": {"content": [{"type": "text", "text": "no"}]}}),
		&UnderWay::default(),
	);
	assert_eq!(ended.unwrap()[0]["status"], "failed");
}

/// An edit that succeeded ends with the diff Pi made of it, as a git patch
/// that names the file absolute. One that failed, and a write, end with
/// their text alone.
#[test]
fn an_edit_ends_with_its_diff() {
	let edit = start(
		"edit",
		json!({"path": "a b", "edits": [{"oldText": "x", "newText": "y"}]}),
	);
	let patch = "--- a b\n+++ a b\n@@ -1,1 +1,1 @@\n-x\n+y\n";
	let end = |failed: bool, under_way: &UnderWay| {
		let line = json!({"toolCallId": "k", "toolName": "edit", "isError": failed,
			"result": {"content": [{"type": "text", "text": "done"}], "details": {"patch": patch}}});
		finished(&line, under_way).unwrap().pop().unwrap()["content"].clone()
	};
	assert_eq!(
		end(false, &edit.under_way),
		json!([{"type": "diff", "changes": [{"operation": "modify", "path": "/w/a b"}],
			"patch": {"format": "git_patch", "text": "diff --git /w/a b /w/a b\n--- /w/a b\t\n+++ /w/a b\t\n@@ -1,1 +1,1 @@\n-x\n+y\n"}},
			{"type": "content", "content": {"type": "text", "text": "done"}}])
	);
	assert_eq!(end(true, &edit.under_way).as_array().unwrap().len(), 1);
	let write = start("write", json!({"path": "a", "content": "b"}));
	assert_eq!(end(false, &write.under_way).as_array().unwrap().len(), 1);
}

/// Each task the subagent tool hands over is a child session, announced
/// working before the call that refers to it and idle before the call
/// ends. One task, several at once, and several in turn all hand over.
#[test]
fn a_subagent_tool_use_hands_each_task_to_a_child_session() {
	let start = |args: Value| start("subagent", args);
	let one = start(json!({"agent": "scout", "task": "find it"}));
	assert_eq!(one.under_way.children, ["k/1"]);
	assert_eq!(
		one.updates[0],
		json!({"sessionUpdate": "subagent_update", "sessionId": "k/1", "title": "scout",
			"description": "find it", "state": {"state": "running"}})
	);
	assert_eq!(
		one.updates[1]["content"],
		json!([{"type": "session", "sessionId": "k/1"}])
	);
	for field in ["tasks", "chain"] {
		let tasks = json!([{"agent": "scout", "task": "a"}, {"agent": "worker", "task": "b"}]);
		let several = start(json!({ field: tasks }));
		assert_eq!(several.under_way.children, ["k/1", "k/2"], "{field}");
		assert_eq!(several.updates[1]["title"], "worker");
		assert_eq!(several.updates.len(), 3);
	}
	let ended = finished(
		&json!({"toolCallId": "k", "result": {"content": [{"type": "text", "text": "found"}]}}),
		&one.under_way,
	)
	.unwrap();
	assert_eq!(
		ended[0],
		json!({"sessionUpdate": "subagent_update", "sessionId": "k/1",
			"state": {"state": "idle", "stopReason": "end_turn"}})
	);
	assert_eq!(
		ended[1]["content"],
		json!([{"type": "session", "sessionId": "k/1"},
			{"type": "content", "content": {"type": "text", "text": "found"}}])
	);
}

#[test]
fn a_dialog_pi_has_not_documented_asks_nothing() {
	assert_eq!(question(&json!({"method": "setStatus", "title": "x"})), None);
	assert_eq!(
		question(&json!({"method": "select", "title": "x"})),
		None,
		"a choice needs its options"
	);
}

#[test]
fn usage_waits_for_a_model_to_report_it() {
	assert_eq!(usage(&json!({"contextUsage": null})), None);
	assert_eq!(commands(&json!({}))["availableCommands"], json!([]));
}
