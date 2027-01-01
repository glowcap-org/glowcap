//! A subagent's work: the one step that shows its run in the turn, when the
//! run opens and closes, the steps that stand within it, and what of its
//! session never reaches the turn.
use super::{
	super::work::MAX_WORK_BYTES,
	audience::{current, first_turn},
	*,
};

mod handing;

const CHILD: &str = "c1";

fn announced(id: &str, description: &str) -> Value {
	json!({"sessionUpdate": "subagent_update", "sessionId": id, "title": "scout",
		"description": description, "state": {"state": "running"}})
}

fn idle(id: &str, reason: &str) -> Value {
	json!({"sessionUpdate": "subagent_update", "sessionId": id,
		"state": {"state": "idle", "stopReason": reason}})
}

/// A message from session `from` to session `to`, with an id of its own.
fn message(from: &str, to: &str, text: &str) -> Value {
	json!({"sessionUpdate": "session_message", "messageId": format!("{from}>{to}:{text}"),
		"senderSessionId": from, "recipientSessionId": to, "content": [{"type": "text", "text": text}]})
}

fn call(id: &str, status: &str, text: &str) -> Value {
	json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "title": "grep loop", "kind": "execute",
		"status": status, "content": [{"type": "content", "content": {"type": "text", "text": text}}]})
}

fn said(text: &str) -> Value {
	json!({"sessionUpdate": "agent_message_chunk", "messageId": format!("a:{text}"),
		"content": {"type": "text", "text": text}})
}

fn begin(key: &str, tool: Tool) -> Signal {
	Signal::Step(Step::of(Act::Begin { key: key.into(), tool }))
}

fn end(key: &str, failed: bool, result: &str) -> Signal {
	Signal::Step(Step::of(Act::End {
		key: key.into(),
		failed,
		result: result.into(),
		cut: false,
	}))
}

fn agent(summary: &str, task: &str) -> Tool {
	Tool::Agent {
		name: Some("scout".into()),
		summary: Some(summary.into()),
		task: task.into(),
	}
}

fn grep() -> Tool {
	Tool::Run {
		command: "grep loop".into(),
	}
}

/// `signal` as the work of the subagent `CHILD`.
fn inside(signal: Signal) -> Signal {
	match signal {
		Signal::Step(step) => Signal::Step(step.within(Some(CHILD))),
		other => other,
	}
}

/// A run whose subagent `CHILD` has its task, whose step opens at the
/// adapter's next line.
fn handed() -> Run {
	let mut run = working(false);
	run.update(announced(CHILD, "explorer"));
	assert_eq!(run.update(message(SESSION, CHILD, "find the loop")).0, []);
	run
}

/// A run whose subagent `CHILD` is at work in its open step.
fn at_work() -> Run {
	let mut run = handed();
	let (signals, _) = run.update_in(CHILD, call("t1", "in_progress", ""));
	assert_eq!(
		signals,
		[
			begin(CHILD, agent("explorer", "find the loop")),
			inside(begin("c1/t1", grep()))
		]
	);
	run
}

#[test]
fn a_subagent_shows_its_calls_within_one_step_that_closes_with_its_answer() {
	let mut run = at_work();
	let (signals, _) = run.update_in(CHILD, call("t1", "completed", "retry.rs"));
	assert_eq!(signals, [inside(end("c1/t1", false, "retry.rs"))]);
	assert_eq!(run.update(idle(CHILD, "end_turn")).0, [], "idle alone closes nothing");
	assert_eq!(run.update(message(CHILD, SESSION, "it is in retry.rs")).0, []);
	let (signals, _) = run.update(said("Found it."));
	assert_eq!(
		signals,
		[end(CHILD, false, "it is in retry.rs"), prose("Found it.")],
		"the step ends before the parent's words"
	);
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final("Found it.".into())]);
}

/// A subagent's edit that waits for its diff is the subagent's
/// work when a line of the parent's releases it, and it ends in place.
#[test]
fn a_subagents_edit_waiting_for_its_diff_stays_within_its_step() {
	let mut run = at_work();
	let edit = |status: &str, diff: bool| {
		let mut update = json!({"sessionUpdate": "tool_call_update", "toolCallId": "e1", "kind": "edit",
			"title": "Edit a.rs", "status": status});
		if diff {
			update["content"] = json!([{"type": "diff", "changes": [{"path": "a.rs"}]}]);
		}
		update
	};
	assert_eq!(
		run.update_in(CHILD, edit("in_progress", false)).0,
		[],
		"it waits for its diff"
	);
	let (signals, _) = run.update(json!({"sessionUpdate": "plan_update", "entries": []}));
	assert!(
		matches!(&signals[0], Signal::Step(Step { act: Act::Begin { key, .. }, within: Some(within) })
			if key == "c1/e1" && within == CHILD),
		"{signals:?}"
	);
	let (signals, _) = run.update_in(CHILD, edit("completed", true));
	assert!(
		matches!(&signals[..], [Signal::Step(Step { act: Act::End { key, .. }, within: Some(within) })]
			if key == "c1/e1" && within == CHILD),
		"{signals:?}"
	);
}

/// Once a run closed, the subagent's late work opens nothing, and
/// no subagent work clears the parent's answer.
#[test]
fn work_after_a_subagents_step_closed_shows_nothing_and_leaves_the_answer() {
	let mut run = at_work();
	run.update_in(CHILD, call("t1", "completed", "retry.rs"));
	run.update(idle(CHILD, "end_turn"));
	let (signals, _) = run.update(said("Draft."));
	assert_eq!(signals, [end(CHILD, false, ""), prose("Draft.")]);
	for late in [
		call("t1", "completed", "retry.rs"),
		json!({"sessionUpdate": "terminal_update", "terminalId": "x1", "exitStatus": {"exitCode": 0}}),
		json!({"sessionUpdate": "terminal_output_chunk", "terminalId": "x1", "data": "aGk="}),
		call("t2", "in_progress", ""),
	] {
		assert_eq!(run.update_in(CHILD, late.clone()).0, [], "{late}");
	}
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final("Draft.".into())]);
}

/// A subagent the parent handed nothing opens its step at its own
/// first work, and leaves the parent's draft alone.
#[test]
fn a_subagents_own_first_work_opens_its_step_without_touching_the_answer() {
	let mut run = working(false);
	run.update(announced(CHILD, "explorer"));
	run.update(said("Before."));
	let (signals, _) = run.update_in(CHILD, call("t1", "in_progress", ""));
	assert_eq!(
		signals,
		[begin(CHILD, agent("explorer", "")), inside(begin("c1/t1", grep()))]
	);
	let (signals, _) = run.ended("end_turn");
	assert_eq!(
		signals,
		[Signal::Final("Before.".into())],
		"a subagent still at work is left open"
	);
}

/// A subagent that stopped for any other reason fails its step,
/// with its answer or the stop's reason. A cancelled one ends as a
/// cancelled tool call does.
#[test]
fn a_subagents_step_fails_by_how_its_work_stopped() {
	for (reason, answer, result) in [
		("refusal", None, "the agent refused the request"),
		("max_tokens", Some("half of it"), "half of it"),
		("cancelled", None, ""),
	] {
		let mut run = at_work();
		run.update(idle(CHILD, reason));
		if let Some(answer) = answer {
			run.update(message(CHILD, SESSION, answer));
		}
		let (signals, _) = run.update(said("Next."));
		assert_eq!(signals[0], end(CHILD, true, result), "{reason}");
	}
}

/// A prompt held while the agent works on its own sees that work's steps, so
/// a subagent that finishes in it is closed too, and the work still gives no
/// answer.
#[test]
fn work_the_agent_began_on_its_own_closes_its_finished_subagents() {
	let (mut run, _) = Run::open(Setup {
		resume: Some(testing::resume(OLD)),
		..setup()
	});
	run.respond(0, initialized(false));
	run.state("running");
	run.respond(1, json!({}));
	run.update(json!({"sessionUpdate": "subagent_update", "sessionId": CHILD, "title": "scout"}));
	run.update(message(SESSION, CHILD, "find the loop"));
	run.update_in(CHILD, call("t1", "in_progress", ""));
	run.update(message(CHILD, SESSION, "in retry.rs"));
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [end(CHILD, false, "in retry.rs")]);
}

/// The turn's end closes a subagent that is idle, or answered with
/// no report that it still works, with its answer. One reported at work, or
/// never reported and with no answer, gets no end, and the record says the
/// bot lost contact with it.
#[test]
fn the_turns_end_closes_each_subagent_that_is_done() {
	let mut run = at_work();
	run.update(idle(CHILD, "end_turn"));
	run.update(message(CHILD, SESSION, "it is in retry.rs"));
	let (signals, _) = run.ended("end_turn");
	assert_eq!(
		signals,
		[end(CHILD, false, "it is in retry.rs"), Signal::Final(String::new())]
	);

	let unreported = |answer: Option<&str>| {
		let mut run = working(false);
		run.update(json!({"sessionUpdate": "subagent_update", "sessionId": CHILD, "title": "scout"}));
		run.update(message(SESSION, CHILD, "find the loop"));
		run.update_in(CHILD, call("t1", "in_progress", ""));
		if let Some(answer) = answer {
			run.update(message(CHILD, SESSION, answer));
		}
		run.ended("end_turn").0
	};
	assert_eq!(
		unreported(Some("in retry.rs")),
		[end(CHILD, false, "in retry.rs"), Signal::Final(String::new())]
	);
	assert_eq!(unreported(None), [Signal::Final(String::new())]);

	let mut run = at_work();
	run.update(message(CHILD, SESSION, "a draft"));
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final(String::new())], "reported at work");
}

/// A new task to a subagent that is done closes its step, and the
/// task opens the next one.
#[test]
fn a_new_task_closes_the_last_step_and_opens_another() {
	let mut run = at_work();
	run.update(idle(CHILD, "end_turn"));
	run.update(message(CHILD, SESSION, "it is in retry.rs"));
	let (signals, _) = run.update(message(SESSION, CHILD, "look again"));
	assert_eq!(signals, [end(CHILD, false, "it is in retry.rs")]);
	let (signals, _) = run.update(announced(CHILD, "explorer"));
	assert_eq!(signals, [begin(CHILD, agent("explorer", "look again"))]);
}

/// An agent that never mirrors its subagent's state: the
/// subagent's own idle report is the same event, and the turn still runs.
#[test]
fn a_subagents_own_idle_report_counts_as_the_mirror() {
	let mut run = at_work();
	let own = json!({"sessionUpdate": "state_update", "state": "idle", "stopReason": "end_turn"});
	assert_eq!(run.update_in(CHILD, own.clone()).0, []);
	assert_eq!(run.update_in(CHILD, own).0, [], "a repeated report changes nothing");
	assert!(!run.client.settled(), "the turn still runs");
	run.update(message(CHILD, SESSION, "it is in retry.rs"));
	let (signals, _) = run.update(said("Found it."));
	assert_eq!(signals, [end(CHILD, false, "it is in retry.rs"), prose("Found it.")]);
}

#[test]
fn a_subagents_words_are_never_the_turns() {
	let mut run = at_work();
	for kind in ["agent_message_chunk", "agent_thought_chunk"] {
		let words = json!({"sessionUpdate": kind, "messageId": "s1",
			"content": {"type": "text", "text": "the subagent's words"}});
		assert_eq!(run.update_in(CHILD, words).0, [], "{kind}");
	}
	let whole = json!({"sessionUpdate": "agent_message", "messageId": "s2",
		"content": [{"type": "text", "text": "the subagent's message"}]});
	assert_eq!(run.update_in(CHILD, whole).0, []);
	run.update(said("Mine."));
	let (signals, _) = run.ended("end_turn");
	assert!(signals.contains(&Signal::Final("Mine.".into())), "{signals:?}");
}

#[test]
fn a_subagents_state_never_ends_or_changes_the_turn() {
	let mut run = at_work();
	for state in [
		json!({"state": "idle", "stopReason": "refusal"}),
		json!({"state": "requires_action"}),
	] {
		let mut update = state;
		update["sessionUpdate"] = json!("state_update");
		assert_eq!(run.update_in(CHILD, update).0, []);
	}
	assert!(!run.client.settled(), "the turn still runs");
	let (signals, _) = run.update(call("t1", "in_progress", ""));
	assert!(!signals.is_empty(), "the turn's own work still reads");
}

#[test]
fn a_subagents_settings_commands_usage_info_and_cursor_are_dropped() {
	let mut run = at_work();
	for update in [
		json!({"sessionUpdate": "config_option_update", "configOptions": [{"configId": "model", "name": "Model",
			"type": "select", "currentValue": "opus", "options": [{"value": "opus", "name": "Opus"}]}]}),
		json!({"sessionUpdate": "available_commands_update", "availableCommands": [{"name": "review", "description": "Review"}]}),
		json!({"sessionUpdate": "usage_update", "used": 10, "size": 100}),
		json!({"sessionUpdate": "session_info_update", "title": "The subagent's title"}),
		json!({"sessionUpdate": "cursor_update", "cursorId": "after:x"}),
		json!({"sessionUpdate": "subagent_update", "sessionId": "grandchild", "title": "deeper"}),
	] {
		assert_eq!(run.update_in(CHILD, update.clone()).0, [], "{update}");
	}
	assert!(
		!run.client.owns("grandchild"),
		"a subagent's own subagents stay unknown"
	);
}

/// An update of a session nobody announced is dropped, and so is an
/// announcement that names the session itself.
#[test]
fn an_update_of_a_session_nobody_announced_is_dropped() {
	let mut run = working(false);
	assert_eq!(run.update_in("stranger", call("t1", "in_progress", "")).0, []);
	assert_eq!(
		run.update(message(SESSION, "stranger", "do this")).0.len(),
		1,
		"a message read as any update"
	);
	run.update(announced(SESSION, "itself"));
	assert!(!run.client.work.knows(SESSION));
}

/// A subagent announced before the next audience's prompt belongs to the
/// earlier one, and its calls never reach the turn.
#[test]
fn a_subagent_announced_before_the_prompt_belongs_to_the_earlier_audience() {
	let mut run = working(false);
	run.update(announced("old-child", "explorer"));
	run.ended("end_turn");
	assert!(run.client.separate_audience());
	run.client.next("m3", "next audience").unwrap();
	run.update(announced("pre-echo-child", "explorer"));
	run.inserted(3, "u2");
	run.state("running");
	for session in ["old-child", "pre-echo-child"] {
		assert_eq!(run.update_in(session, call("t1", "in_progress", "")).0, [], "{session}");
	}
	run.update(from("u2", announced("current-child", "explorer")));
	let (signals, _) = run.update_in("current-child", call("t1", "in_progress", ""));
	assert_eq!(signals.len(), 2, "the step and its call: {signals:?}");
}

/// In a shared session, a subagent's calls spend the work budget the turn's
/// own calls spend.
#[test]
fn a_subagents_calls_spend_the_turns_work_budget() {
	let mut run = first_turn();
	let size = crate::runner::MAX_LINE_BYTES / 2;
	let raw = json!("x".repeat(size));
	let held = |id: &str| {
		json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "kind": "execute",
			"status": "in_progress", "_meta": {"raw": raw}})
	};
	let fits = MAX_WORK_BYTES / size - 1;
	for id in 0..fits / 2 {
		assert!(!run.update(current(held(&format!("own{id}")), "u1")).0.is_empty());
	}
	run.update(current(announced(CHILD, "explorer"), "u1"));
	for id in fits / 2..fits {
		let (signals, _) = run.update_in(CHILD, held(&id.to_string()));
		assert!(!signals.is_empty(), "{id}");
	}
	let (signals, _) = run.update_in(CHILD, held("over"));
	assert!(
		matches!(&signals[..], [Signal::Failure(FailureKind::Crash, why)] if why.contains("active tool or subagent work limit")),
		"{signals:?}"
	);
}

/// A member's Stop drops the turn, so the client ends none of its
/// subagents' steps, however the agent left them. The record closes each
/// subagent still running stopped, and its row failed.
#[test]
fn a_stopped_turn_leaves_its_subagents_to_the_record() {
	for stopped in [Some("cancelled"), None] {
		let mut run = at_work();
		assert!(run.client.cancel().is_some());
		if let Some(reason) = stopped {
			run.update(idle(CHILD, reason));
		}
		let (signals, _) = run.ended("cancelled");
		assert_eq!(signals, [], "{stopped:?}");
	}
}
