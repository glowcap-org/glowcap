//! A terminal a tool call names: what it wrote is the call's result,
//! whether its updates come before the call or after it, and it is held no
//! longer than its call or the work.
use super::audience::{current, first_turn};
use super::recorded::said;
use super::*;
use crate::bot::harness::acp::bounds::MAX_TERMINALS;
use rooms_application::{base64, live::transcript::MAX_BODY_BYTES};

/// Terminal `terminal` wrote `text`.
fn output(terminal: &str, text: &str) -> Value {
	json!({"sessionUpdate": "terminal_output_chunk", "terminalId": terminal,
		"data": base64::encode(text.as_bytes())})
}

/// The command `call` runs in terminal `terminal`, at `status`.
fn command(call: &str, terminal: &str, status: &str) -> Value {
	json!({"sessionUpdate": "tool_call_update", "toolCallId": call, "kind": "execute", "title": "make",
		"status": status, "content": [{"type": "terminal", "terminalId": terminal}]})
}

fn status(call: &str, status: &str) -> Value {
	json!({"sessionUpdate": "tool_call_update", "toolCallId": call, "status": status})
}

fn told(run: &mut Run, update: Value) -> Vec<String> {
	run.update(update).0.iter().map(said).collect::<Vec<_>>()
}

/// What a running command prints shows the agent at work. A terminal no
/// call holds, and one whose call ended, show nothing.
#[test]
fn a_running_commands_output_shows_the_agent_at_work() {
	let mut run = working(false);
	assert!(!run.works(output("t1", "early\r\n")));
	told(&mut run, command("c1", "t1", "in_progress"));
	assert!(run.works(output("t1", "built\r\n")));
	assert!(run.works(status("c1", "in_progress")));
	told(&mut run, status("c1", "completed"));
	assert!(!run.works(output("t1", "late\r\n")));
	assert!(!run.works(status("c1", "in_progress")));
}

/// Output written before any call names the terminal waits for the call,
/// and no terminal update is a step of its own.
#[test]
fn a_terminal_that_writes_before_its_call_is_named_is_read_into_the_call() {
	let mut run = working(false);
	let started = json!({"sessionUpdate": "terminal_update", "terminalId": "t1", "command": "make", "cwd": "/w"});
	assert_eq!(told(&mut run, started), Vec::<String>::new());
	assert_eq!(told(&mut run, output("t1", "built\r\n")), Vec::<String>::new());
	assert_eq!(
		told(&mut run, command("c1", "t1", "in_progress")),
		["begin c1 Run { command: \"make\" }"]
	);
	assert_eq!(told(&mut run, output("t1", "done\r\n")), Vec::<String>::new());
	let exited = json!({"sessionUpdate": "terminal_update", "terminalId": "t1", "exitStatus": {"exitCode": 0}});
	assert_eq!(told(&mut run, exited), Vec::<String>::new());
	assert_eq!(
		told(&mut run, status("c1", "completed")),
		["end c1 failed=false cut=false \"built\\ndone\\n\""]
	);
	assert_eq!(run.client.work.terminals_held(), 0, "the call ended");
}

/// Output written after the call names the terminal is its result, an
/// update that carries the whole output replaces what was written, and the
/// text the call carries comes first.
#[test]
fn a_terminal_named_before_it_writes_ends_its_call_with_the_whole_output() {
	let mut run = working(false);
	told(&mut run, command("c1", "t1", "in_progress"));
	told(&mut run, output("t1", "partial"));
	let whole = json!({"sessionUpdate": "terminal_update", "terminalId": "t1",
		"output": {"data": base64::encode(b"whole\n"), "truncated": false}});
	assert_eq!(told(&mut run, whole), Vec::<String>::new());
	let failed = json!({"sessionUpdate": "tool_call_update", "toolCallId": "c1", "status": "failed",
		"content": [{"type": "content", "content": {"type": "text", "text": "exit 2"}}]});
	assert_eq!(
		told(&mut run, failed),
		["end c1 failed=true cut=false \"exit 2\\nwhole\\n\""]
	);
	assert_eq!(told(&mut run, output("t1", "late")), Vec::<String>::new());
}

/// A terminal no call names is dropped with the work.
#[test]
fn a_terminal_no_call_names_is_dropped_with_the_work() {
	let mut run = working(false);
	assert_eq!(told(&mut run, output("t9", "lost")), Vec::<String>::new());
	assert_eq!(run.client.work.terminals_held(), 1);
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final(String::new())]);
	assert_eq!(run.client.work.terminals_held(), 0);
}

/// The work holds [`MAX_TERMINALS`] terminals at once. A call that names a
/// terminal past them ends cut, and so does a call whose output passes the
/// bound a call's content has, or holds text that is not base64.
#[test]
fn terminals_are_bounded_in_count_and_their_output_by_the_calls_bound() {
	let mut run = working(false);
	for n in 0..MAX_TERMINALS {
		told(&mut run, output(&format!("t{n}"), "x"));
	}
	told(&mut run, output("past", "x"));
	assert_eq!(run.client.work.terminals_held(), MAX_TERMINALS);
	told(&mut run, command("c1", "past", "in_progress"));
	assert_eq!(
		told(&mut run, status("c1", "completed")),
		["end c1 failed=false cut=true \"\""]
	);

	let mut run = working(false);
	told(&mut run, command("c2", "t2", "in_progress"));
	told(&mut run, output("t2", "kept\n"));
	told(&mut run, output("t2", &"y".repeat(MAX_BODY_BYTES)));
	assert_eq!(
		told(&mut run, status("c2", "completed")),
		["end c2 failed=false cut=true \"kept\\n\""]
	);

	let mut run = working(false);
	told(&mut run, command("c3", "t3", "in_progress"));
	told(
		&mut run,
		json!({"sessionUpdate": "terminal_output_chunk", "terminalId": "t3", "data": "not base64"}),
	);
	assert_eq!(
		told(&mut run, status("c3", "completed")),
		["end c3 failed=false cut=true \"\""]
	);
}

/// Where several conversations share the session, a terminal is read only
/// under a prompt of this audience, or once this audience holds it. One
/// from another audience is never held, and one that names no prompt is
/// held only when this audience already holds it.
#[test]
fn a_shared_session_holds_only_the_terminals_of_its_audience() {
	let mut run = first_turn();
	assert_eq!(
		told(&mut run, current(output("t1", "built\r\n"), "u1")),
		Vec::<String>::new()
	);
	assert_eq!(
		told(&mut run, current(output("other", "theirs"), "u9")),
		Vec::<String>::new()
	);
	assert_eq!(told(&mut run, output("unknown", "nobody's")), Vec::<String>::new());
	assert_eq!(run.client.work.terminals_held(), 1, "only this audience's terminal");
	assert_eq!(
		told(&mut run, current(command("c1", "t1", "in_progress"), "u1")),
		["begin c1 Run { command: \"make\" }"]
	);
	assert_eq!(told(&mut run, output("t1", "done\r\n")), Vec::<String>::new());
	assert_eq!(
		told(&mut run, current(status("c1", "completed"), "u1")),
		["end c1 failed=false cut=false \"built\\ndone\\n\""]
	);
	assert_eq!(run.client.work.terminals_held(), 0);
	assert!(run.client.separate_audience(), "the work released what it held");
}

/// A command that colors what it prints ends with the text it printed.
#[test]
fn a_colored_output_ends_as_its_plain_text() {
	let mut run = working(false);
	told(&mut run, command("c1", "t1", "in_progress"));
	told(&mut run, output("t1", "\x1b[1;32mok\x1b[0m 3 passed\r\n"));
	assert_eq!(
		told(&mut run, status("c1", "completed")),
		["end c1 failed=false cut=false \"ok 3 passed\\n\""]
	);
}

/// Each terminal owns what it wrote, so a call that runs two ends with both
/// outputs in the order its content names them, each as its last whole
/// update left it.
#[test]
fn a_call_with_two_terminals_ends_with_both_outputs() {
	let mut run = working(false);
	let both = json!({"sessionUpdate": "tool_call_update", "toolCallId": "c1", "kind": "execute", "title": "make",
		"status": "in_progress", "content": [{"type": "terminal", "terminalId": "t2"}, {"type": "terminal", "terminalId": "t1"}]});
	told(&mut run, both);
	let whole = |terminal: &str, text: &str| {
		json!({"sessionUpdate": "terminal_update", "terminalId": terminal,
			"output": {"data": base64::encode(text.as_bytes()), "truncated": false}})
	};
	for (terminal, text) in [("t1", "one"), ("t2", "two"), ("t1", "one again"), ("t2", "two again")] {
		assert_eq!(told(&mut run, whole(terminal, text)), Vec::<String>::new());
	}
	assert_eq!(
		told(&mut run, status("c1", "completed")),
		["end c1 failed=false cut=false \"two again\\none again\""]
	);
}
