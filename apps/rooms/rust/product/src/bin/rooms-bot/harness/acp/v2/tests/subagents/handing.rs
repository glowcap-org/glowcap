//! How the parent hands a subagent its task: in a call that refers to it, or
//! in a message streamed in chunks. And how many subagents the client holds.
use super::*;
use crate::bot::harness::acp::{bounds::MAX_SUBAGENTS, v2::work::MAX_PRIOR_UPDATES};

/// A call of the parent's, `id`, whose content refers to `children`.
fn refer(id: &str, children: &[&str]) -> Value {
	let content: Vec<Value> = children
		.iter()
		.map(|child| json!({"type": "session", "sessionId": child}))
		.collect();
	json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "title": "subagent",
		"kind": "other", "status": "in_progress", "content": content})
}

/// A call of the parent's that refers only to subagents with no
/// run in the turn hands them their tasks. It shows one step for each, in
/// place of its own, and each ends with the call's result: a failed call
/// fails them with its text, and a subagent's own failure fails it.
#[test]
fn a_call_that_refers_to_subagents_never_run_hands_them_their_tasks() {
	let mut run = working(false);
	run.update(announced("c1", "explorer"));
	run.update(announced("c2", "worker"));
	run.update(said("Draft."));
	let (signals, _) = run.update(refer("t1", &["c1"]));
	assert_eq!(signals, [begin("c1", agent("explorer", ""))]);
	assert_eq!(run.update(idle("c1", "end_turn")).0, []);
	let (signals, _) = run.update(call("t1", "completed", "found it"));
	assert_eq!(signals, [end("c1", false, "found it")]);

	run.update(message(SESSION, "c1", "look again"));
	run.update(message(SESSION, "c2", "fix it"));
	let (signals, _) = run.update(refer("t2", &["c1", "c2"]));
	assert_eq!(
		signals,
		[
			begin("c1", agent("explorer", "look again")),
			begin(
				"c2",
				Tool::Agent {
					name: Some("scout".into()),
					summary: Some("worker".into()),
					task: "fix it".into()
				}
			)
		],
		"the tasks the messages handed open with the call"
	);
	// As Pi's subagent tool does, the subagent stops with an error before
	// its call fails with the reason.
	run.update(idle("c1", "error"));
	run.update(idle("c2", "end_turn"));
	let (signals, _) = run.update(call("t2", "failed", "the model call failed"));
	assert_eq!(
		signals,
		[
			end("c1", true, "the model call failed"),
			end("c2", true, "the model call failed")
		]
	);
	let (signals, _) = run.ended("end_turn");
	assert_eq!(
		signals,
		[Signal::Final(String::new())],
		"the hand-off cleared the draft"
	);
}

/// A call that refers to a subagent at work in the turn, or done
/// with it, is a tool like any other, and opens or closes nothing.
#[test]
fn a_call_that_refers_to_a_subagent_already_run_is_a_tool() {
	let mut run = at_work();
	let tool = |signals: &[Signal], key: &str| matches!(signals, [Signal::Step(Step { act: Act::Begin { key: begun, tool: Tool::Other { .. } }, within: None })] if begun == key);
	let (signals, _) = run.update(refer("t2", &[CHILD]));
	assert!(tool(&signals, "t2"), "at work: {signals:?}");
	let (signals, _) = run.update(call("t2", "completed", "waited"));
	assert_eq!(signals, [end("t2", false, "waited")], "the subagent's step stays open");

	run.update(idle(CHILD, "end_turn"));
	let (signals, _) = run.update(refer("t3", &[CHILD]));
	assert_eq!(signals[0], end(CHILD, false, ""), "the parent moved on");
	assert!(tool(&signals[1..], "t3"), "done: {signals:?}");

	let (signals, _) = run.update(refer("t4", &[CHILD, "stranger"]));
	assert!(tool(&signals, "t4"), "a session nobody announced: {signals:?}");
}

/// A subagent's own call never hands work to a sibling.
#[test]
fn a_subagents_call_never_hands_work_to_a_sibling() {
	let mut run = at_work();
	run.update(announced("c2", "worker"));
	let (signals, _) = run.update_in(CHILD, refer("t2", &["c2"]));
	assert!(
		matches!(&signals[..], [Signal::Step(Step { act: Act::Begin { key, tool: Tool::Other { .. } }, within: Some(within) })]
			if key == "c1/t2" && within == CHILD),
		"{signals:?}"
	);
	assert!(run.client.work.unrun("c2"), "the sibling has no run");
}

/// A message's chunks add to the task or the answer its upsert
/// named, and an upsert's content replaces them. A chunk no upsert named is
/// dropped, and none is ever a raw step.
#[test]
fn a_messages_chunks_join_its_task_or_its_answer() {
	let chunk = |message: &str, text: &str| {
		json!({"sessionUpdate": "session_message_chunk", "messageId": message,
			"content": {"type": "text", "text": text}})
	};
	let mut run = working(false);
	run.update(announced(CHILD, "explorer"));
	assert_eq!(run.update(chunk("early", "before any upsert")).0, []);
	let upsert = |from: &str, to: &str, id: &str| {
		json!({"sessionUpdate": "session_message", "messageId": id, "senderSessionId": from,
			"recipientSessionId": to})
	};
	run.update(upsert(SESSION, CHILD, "task"));
	assert_eq!(run.update(chunk("task", "find ")).0, []);
	assert_eq!(run.update(chunk("task", "the loop")).0, []);
	let (signals, _) = run.update(idle(CHILD, "end_turn"));
	assert_eq!(signals, [begin(CHILD, agent("explorer", "find the loop"))]);

	run.update(upsert(CHILD, SESSION, "reply"));
	run.update(chunk("reply", "it is in "));
	run.update(chunk("reply", "retry.rs"));
	let (signals, _) = run.update(said("Found it."));
	assert_eq!(signals, [end(CHILD, false, "it is in retry.rs"), prose("Found it.")]);

	let mut run = at_work();
	run.update(idle(CHILD, "end_turn"));
	run.update(upsert(CHILD, SESSION, "reply"));
	run.update(chunk("reply", "a draft"));
	let mut whole = upsert(CHILD, SESSION, "reply");
	whole["content"] = json!([{"type": "text", "text": "the answer"}]);
	run.update(whole);
	let (signals, _) = run.update(said("Done."));
	assert_eq!(signals[0], end(CHILD, false, "the answer"));
}

/// A subagent's task and answer spend the work budget whether or not
/// the session is shared.
#[test]
fn a_subagents_task_spends_the_work_budget_in_any_session() {
	let mut run = working(false);
	run.update(announced(CHILD, "explorer"));
	let (signals, _) = run.update(message(SESSION, CHILD, &"x".repeat(MAX_WORK_BYTES)));
	assert!(
		matches!(&signals[..], [Signal::Failure(FailureKind::Crash, why)] if why.contains("active tool or subagent work limit")),
		"{signals:?}"
	);
}

/// At the bound a new subagent forgets the oldest with no run under
/// way, and is refused while every one held has a run under way.
#[test]
fn at_the_bound_the_oldest_subagent_done_is_forgotten() {
	let announce = |run: &mut Run, id: &str| {
		run.update(json!({"sessionUpdate": "subagent_update", "sessionId": id, "title": "scout"}));
	};
	let mut run = working(false);
	for number in 0..MAX_SUBAGENTS {
		announce(&mut run, &format!("c{number}"));
	}
	announce(&mut run, "late");
	assert!(!run.client.owns("c0"), "the oldest is forgotten");
	assert!(run.client.owns("c1") && run.client.owns("late"));

	let mut run = working(false);
	for number in 0..MAX_SUBAGENTS {
		let child = format!("c{number}");
		announce(&mut run, &child);
		run.update(message(SESSION, &child, "work"));
	}
	announce(&mut run, "late");
	assert!(!run.client.owns("late"), "every subagent held is at work");
	assert!(run.client.owns("c0"));

	// A subagent last reported working is kept, as the relay keeps it.
	let mut run = working(false);
	for number in 0..MAX_SUBAGENTS {
		run.update(announced(&format!("c{number}"), "explorer"));
	}
	announce(&mut run, "late");
	assert!(!run.client.owns("late"), "every subagent held is reported working");
}

/// Rounds of a task handed, its step opened, answered, and closed leave the
/// work budget holding what the first round left.
#[test]
fn a_subagents_rounds_leave_the_work_budget_as_they_found_it() {
	let mut run = working(false);
	run.update(announced(CHILD, "explorer"));
	let round = |run: &mut Run, n: usize| {
		run.update(message(SESSION, CHILD, &format!("task {n:04}")));
		run.update(said(&format!("waiting {n:04}")));
		run.update(message(CHILD, SESSION, &format!("answer {n:04}")));
		run.update(idle(CHILD, "end_turn"));
		let (signals, _) = run.update(said(&format!("next {n:04}")));
		assert_eq!(signals[0], end(CHILD, false, &format!("answer {n:04}")), "{n}");
	};
	round(&mut run, 0);
	let held = run.client.work.held_bytes();
	for n in 1..64 {
		round(&mut run, n);
	}
	assert_eq!(run.client.work.held_bytes(), held);
}

/// A message is the one its id names. A task message sent again
/// once its step closed opens nothing and leaves the parent's answer, and a
/// patch that names only the id, its content or its copy's id, patches that
/// message and is never a step of its own.
#[test]
fn a_message_is_the_one_its_id_names_whatever_the_upsert_omits() {
	let mut run = at_work();
	run.update(idle(CHILD, "end_turn"));
	run.update(message(CHILD, SESSION, "a draft"));
	let reply = message(CHILD, SESSION, "a draft")["messageId"].clone();
	let content_only = json!({"sessionUpdate": "session_message", "messageId": reply,
		"content": [{"type": "text", "text": "it is in retry.rs"}]});
	assert_eq!(run.update(content_only).0, [], "the answer is patched, and no step");
	let (signals, _) = run.update(said("Found it."));
	assert_eq!(signals, [end(CHILD, false, "it is in retry.rs"), prose("Found it.")]);

	let task = message(SESSION, CHILD, "find the loop");
	assert_eq!(run.update(task.clone()).0, [], "the task sent again opens nothing");
	let mut late = json!({"sessionUpdate": "session_message", "messageId": task["messageId"]});
	late["recipientMessageId"] = task["messageId"].clone();
	assert_eq!(run.update(late).0, [], "a late copy's id opens nothing");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final("Found it.".into())], "the answer is whole");
}

/// A new task starts from no report of the subagent's work, so
/// the parent's words before the subagent reports leave its step open.
#[test]
fn a_new_task_starts_from_no_report() {
	let mut run = at_work();
	run.update(idle(CHILD, "end_turn"));
	run.update(message(SESSION, CHILD, "look again"));
	let (signals, _) = run.update(said("Waiting."));
	assert_eq!(
		signals,
		[begin(CHILD, agent("explorer", "look again")), prose("Waiting.")]
	);
}

/// A call that handed a task and failed while its subagent still
/// worked fails the step once the subagent is idle, with the call's text.
#[test]
fn a_failed_hand_off_call_keeps_its_failure_until_the_subagent_is_idle() {
	let mut run = working(false);
	run.update(announced(CHILD, "explorer"));
	run.update(refer("t1", &[CHILD]));
	let (signals, _) = run.update(call("t1", "failed", "the model call failed"));
	assert_eq!(signals, [], "the subagent still works");
	run.update(idle(CHILD, "end_turn"));
	let (signals, _) = run.update(said("It failed."));
	assert_eq!(
		signals,
		[end(CHILD, true, "the model call failed"), prose("It failed.")]
	);
}

/// A task or answer a newer one replaced is late: an upsert or chunk of its
/// id is dropped, and never hands a task or answers again.
#[test]
fn a_replaced_message_is_dropped() {
	let mut run = at_work();
	let first = message(SESSION, CHILD, "find the loop");
	run.update(idle(CHILD, "end_turn"));
	run.update(message(SESSION, CHILD, "look again"));
	assert_eq!(run.update(first).0, [], "the first task is late");
	let (signals, _) = run.update(said("Waiting."));
	assert_eq!(signals[0], begin(CHILD, agent("explorer", "look again")));

	let draft = message(CHILD, SESSION, "a draft");
	run.update(draft.clone());
	run.update(message(CHILD, SESSION, "the answer"));
	run.update(draft.clone());
	let chunk = json!({"sessionUpdate": "session_message_chunk", "messageId": draft["messageId"],
		"content": {"type": "text", "text": " and more"}});
	run.update(chunk);
	run.update(idle(CHILD, "end_turn"));
	let (signals, _) = run.update(said("Done."));
	assert_eq!(signals[0], end(CHILD, false, "the answer"));
}

/// A replaced message is late only in its turn. Turns that each hand one
/// subagent new tasks spend none of the prior budget the next turn has.
#[test]
fn a_replaced_message_is_forgotten_at_the_next_turn() {
	let mut run = working(false);
	run.update(announced(CHILD, "explorer"));
	let turns = MAX_PRIOR_UPDATES / 2 + 2;
	for turn in 0..turns {
		for task in ["first", "second", "third"] {
			run.update(message(SESSION, CHILD, &format!("{task} {turn}")));
		}
		let (signals, _) = run.update(said("Waiting."));
		assert_eq!(signals[0], begin(CHILD, agent("explorer", &format!("third {turn}"))));
		run.ended("end_turn");
		let prompt = u64::try_from(turn).unwrap() + 3;
		run.client
			.next("m", "again")
			.expect("the turn before left the session open");
		run.inserted(prompt, &format!("u{prompt}"));
		run.state("running");
	}
}

/// An upsert with no id names no message, so it hands no task and patches
/// none.
#[test]
fn a_message_with_no_id_is_dropped() {
	let mut run = at_work();
	run.update(idle(CHILD, "end_turn"));
	let unnamed = json!({"sessionUpdate": "session_message", "senderSessionId": SESSION,
		"recipientSessionId": CHILD, "content": [{"type": "text", "text": "look again"}]});
	assert_eq!(run.update(unnamed.clone()).0, [], "no task closes the step");
	assert_eq!(run.update(unnamed).0, []);
	let (signals, _) = run.update(said("Next."));
	assert_eq!(signals, [end(CHILD, false, ""), prose("Next.")]);
}
