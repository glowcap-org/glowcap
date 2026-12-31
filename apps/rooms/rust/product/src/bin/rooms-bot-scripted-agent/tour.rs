//! The turn `tour:` plays in `rooms-bot-scripted-agent`, so a development
//! deployment shows a whole turn's record without an agent's time. The
//! agent finds why a test fails and fixes it: it reasons, keeps a plan,
//! searches, reads a file, hands a check to a subagent, edits two files, runs
//! the tests once failing and once passing, and answers. The scripted agent plays
//! one beat each `BEAT`, so the turn's card is seen working, and a cancel
//! ends it between beats.
use serde_json::{Value, json};
use std::time::Duration;

/// How long the scripted agent waits between two beats.
pub const BEAT: Duration = Duration::from_millis(700);

/// One beat of the turn: an update to send, or the answer that ends it.
pub enum Beat {
	Update(Value),
	Answer(String),
}

/// The turn's beats. `tag` keeps the ids of this turn's messages and tool
/// calls apart from any other turn's in the session, and `closing` is added
/// to the answer when it holds anything.
pub fn tour(tag: &str, closing: &str) -> Vec<Beat> {
	let id = |name: &str| format!("{tag}-{name}");
	let scout = id("scout");
	let mut beats = vec![
		thought(
			&id("think-1"),
			"The reconnect test fails only on slow runners, so a wait is probably racing a timer. I'll find where the retry backoff is set before touching the test.",
		),
		plan(&[
			("Find where the retry backoff is set", "in_progress"),
			("Read how the delay grows", "pending"),
			("Cap the delay", "pending"),
			("Run the reconnect tests", "pending"),
		]),
		begin(&id("search"), "search", "retry_backoff", None),
		end(
			&id("search"),
			"completed",
			"src/net/reconnect.rs:42\nsrc/net/reconnect.rs:88\ntests/reconnect.rs:17",
		),
		begin(
			&id("read"),
			"read",
			"Read src/net/reconnect.rs",
			Some("src/net/reconnect.rs"),
		),
		end(
			&id("read"),
			"completed",
			"fn retry_backoff(attempt: u32) -> Duration {\n    Duration::from_millis(500) * 2u32.pow(attempt)\n}",
		),
		message(
			&id("say-1"),
			"The delay doubles on every attempt with no ceiling, so the fourth retry waits 8 seconds, past the test's 5 second deadline.",
		),
		plan(&[
			("Find where the retry backoff is set", "completed"),
			("Read how the delay grows", "completed"),
			("Cap the delay", "in_progress"),
			("Run the reconnect tests", "pending"),
		]),
		Beat::Update(
			json!({"sessionUpdate": "subagent_update", "sessionId": scout, "title": "scout",
			"description": "Check whether any other caller depends on the delay growing without a ceiling.",
			"state": {"state": "running"}}),
		),
		Beat::Update(
			json!({"sessionUpdate": "tool_call_update", "toolCallId": id("hand"), "title": "subagent",
			"kind": "other", "status": "in_progress", "content": [{"type": "session", "sessionId": scout}]}),
		),
	];
	beats.extend(edit(
		&id("edit-1"),
		"src/net/reconnect.rs",
		"@@ -41,3 +41,4 @@\n fn retry_backoff(attempt: u32) -> Duration {\n-    Duration::from_millis(500) * 2u32.pow(attempt)\n+    let delay = Duration::from_millis(500) * 2u32.pow(attempt.min(4));\n+    delay.min(MAX_BACKOFF)\n }\n",
	));
	beats.extend([
		// As Pi's plug does, the subagent is idle before its call ends.
		Beat::Update(json!({"sessionUpdate": "subagent_update", "sessionId": scout,
			"state": {"state": "idle", "stopReason": "end_turn"}})),
		end(&id("hand"), "completed", "No other caller relies on it. The relay client already caps its own delay at 2 seconds."),
		begin(&id("run-1"), "execute", "cargo test -p net reconnect", None),
		end(&id("run-1"), "failed", "running 6 tests\ntest reconnect::gives_up_after_the_deadline ... FAILED\n\nassertion `left == right` failed\n  left: 4\n right: 3\n\ntest result: FAILED. 5 passed; 1 failed"),
		thought(&id("think-2"), "The cap holds. The test still counts the attempts the old delays allowed, so it expects 3 where there are now 4."),
	]);
	beats.extend(edit(
		&id("edit-2"),
		"tests/reconnect.rs",
		"@@ -15,5 +15,5 @@\n     let attempts = dial_until(deadline);\n-    assert_eq!(attempts, 3);\n+    assert_eq!(attempts, 4);\n",
	));
	beats.extend([
		begin(&id("run-2"), "execute", "cargo test -p net reconnect", None),
		end(
			&id("run-2"),
			"completed",
			"running 6 tests\n......\ntest result: ok. 6 passed; 0 failed",
		),
		plan(&[
			("Find where the retry backoff is set", "completed"),
			("Read how the delay grows", "completed"),
			("Cap the delay", "completed"),
			("Run the reconnect tests", "completed"),
		]),
	]);
	let mut answer = String::from(
		"The reconnect test failed because the retry delay doubled with no ceiling, so the fourth retry waited past the test's deadline.\n\n- `retry_backoff` now stops growing at `MAX_BACKOFF`.\n- The test expects the extra attempt the shorter delays allow.\n\nAll 6 reconnect tests pass.",
	);
	if !closing.trim().is_empty() {
		answer.push_str("\n\n");
		answer.push_str(closing.trim());
	}
	beats.push(Beat::Answer(answer));
	beats
}

fn thought(id: &str, text: &str) -> Beat {
	Beat::Update(json!({"sessionUpdate": "agent_thought_chunk", "messageId": id,
		"content": {"type": "text", "text": text}}))
}

fn message(id: &str, text: &str) -> Beat {
	Beat::Update(json!({"sessionUpdate": "agent_message_chunk", "messageId": id,
		"content": {"type": "text", "text": text}}))
}

fn plan(entries: &[(&str, &str)]) -> Beat {
	let entries: Vec<Value> = entries
		.iter()
		.map(|(content, status)| json!({"content": content, "priority": "medium", "status": status}))
		.collect();
	Beat::Update(
		json!({"sessionUpdate": "plan_update", "plan": {"type": "items", "planId": "tour", "entries": entries}}),
	)
}

fn begin(id: &str, kind: &str, title: &str, path: Option<&str>) -> Beat {
	let mut update = json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "title": title, "kind": kind,
		"status": "in_progress"});
	if let Some(path) = path {
		update["locations"] = json!([{"path": path}]);
	}
	Beat::Update(update)
}

fn end(id: &str, status: &str, text: &str) -> Beat {
	Beat::Update(
		json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "status": status,
		"content": [{"type": "content", "content": {"type": "text", "text": text}}]}),
	)
}

/// An edit of `path`, begun and then ended with its diff's hunks.
fn edit(id: &str, path: &str, hunks: &str) -> [Beat; 2] {
	let patch = format!("diff --git a/{path} b/{path}\n--- a/{path}\n+++ b/{path}\n{hunks}");
	[
		begin(id, "edit", path, Some(path)),
		Beat::Update(
			json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "status": "completed",
			"content": [{"type": "diff", "changes": [{"operation": "modify", "path": path}],
				"patch": {"format": "git_patch", "text": patch}}]}),
		),
	]
}
