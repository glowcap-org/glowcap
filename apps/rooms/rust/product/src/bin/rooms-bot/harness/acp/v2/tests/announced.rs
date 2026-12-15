//! A tool call the agent names while it still writes the call's input. The
//! first update says only a placeholder, such as "Terminal", so the step
//! begins once the call's own next update says what it does.
use super::recorded::said;
use super::*;

/// Claude Code's first update of a command it has not finished writing.
fn announced(id: &str) -> Value {
	json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "name": "Bash", "kind": "execute",
		"title": "Terminal", "status": "pending", "rawInput": {},
		"content": [{"type": "terminal", "terminalId": id}]})
}

fn told(run: &mut Run, update: Value) -> Vec<String> {
	run.update(update).0.iter().map(said).collect::<Vec<_>>()
}

const NOTHING: [String; 0] = [];

/// Another call, words, and a terminal update leave an announced call
/// unbegun. Its own next update begins it, even one with no input, and the
/// words said meanwhile are steps of their own.
#[test]
fn an_announced_call_begins_at_its_own_next_update() {
	let mut run = working(false);
	assert_eq!(told(&mut run, announced("c1")), NOTHING);
	assert_eq!(told(&mut run, announced("c2")), NOTHING);
	assert_eq!(run.chunk("m1", "Running it."), [prose("Running it.")]);
	let terminal = json!({"sessionUpdate": "terminal_update", "terminalId": "c1", "command": "ls"});
	assert_eq!(told(&mut run, terminal), NOTHING);
	let usage = json!({"sessionUpdate": "usage_update", "used": 1, "size": 2});
	assert_eq!(
		told(&mut run, usage).len(),
		1,
		"the thread's usage, which begins no call"
	);
	let titled = json!({"sessionUpdate": "tool_call_update", "toolCallId": "c1", "title": "ls"});
	assert_eq!(told(&mut run, titled), ["begin c1 Run { command: \"ls\" }"]);
	let bare = json!({"sessionUpdate": "tool_call_update", "toolCallId": "c2", "_meta": {"seen": true}});
	assert_eq!(told(&mut run, bare), ["begin c2 Run { command: \"Terminal\" }"]);
}

/// An announced call whose next update is its end begins there, before it
/// ends. One still announced when the work ends is not shown.
#[test]
fn an_announced_call_begins_at_its_end_and_is_not_shown_unended() {
	let mut run = working(false);
	told(&mut run, announced("c1"));
	let done = json!({"sessionUpdate": "tool_call_update", "toolCallId": "c1", "title": "true", "status": "completed"});
	assert_eq!(
		told(&mut run, done),
		[
			"begin c1 Run { command: \"true\" }",
			"end c1 failed=false cut=false \"\""
		]
	);
	told(&mut run, announced("c2"));
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final(String::new())]);
}

/// An edit announced without its input waits for it, then waits for its
/// diff, which anything else the adapter writes ends as it does for an edit
/// that came with its input.
#[test]
fn an_announced_edit_waits_for_its_input_then_its_diff() {
	let mut run = working(false);
	let edit = json!({"sessionUpdate": "tool_call_update", "toolCallId": "e1", "name": "Edit", "kind": "edit",
		"title": "Edit", "status": "pending", "rawInput": {}, "locations": []});
	assert_eq!(told(&mut run, edit), NOTHING);
	assert_eq!(run.chunk("m1", "Editing."), [prose("Editing.")]);
	let input = json!({"sessionUpdate": "tool_call_update", "toolCallId": "e1", "title": "Edit a.rs",
		"rawInput": {"file_path": "/w/a.rs"}, "locations": [{"path": "/w/a.rs"}]});
	assert_eq!(
		told(&mut run, input),
		NOTHING,
		"the edit has its input and waits for its diff"
	);
	let signals = run.chunk("m1", " Still.");
	assert_eq!(
		said(&signals[0]),
		"begin e1 Other { name: \"Edit\", input: \"{\\\"file_path\\\":\\\"/w/a.rs\\\"}\" }"
	);
	assert_eq!(signals[1..], [prose(" Still.")]);
}

/// A call named with its input begins at once, whether it is `pending` or
/// already `in_progress`.
#[test]
fn a_call_named_with_its_input_begins_at_once() {
	let mut run = working(false);
	for (id, status) in [("c1", "pending"), ("c2", "in_progress")] {
		let named = json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "kind": "execute",
			"title": "ls", "status": status, "rawInput": {"command": "ls"}});
		assert_eq!(told(&mut run, named), [format!("begin {id} Run {{ command: \"ls\" }}")]);
	}
	let bare = json!({"sessionUpdate": "tool_call_update", "toolCallId": "c3", "kind": "execute",
		"title": "pwd", "status": "in_progress"});
	assert_eq!(
		told(&mut run, bare),
		["begin c3 Run { command: \"pwd\" }"],
		"Codex names no input"
	);
}
