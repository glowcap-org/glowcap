//! One adapter process across turns: the next turn prompts the same session
//! with a record of its own, Stop cancels the turn's work, and the session
//! closes.
use super::*;
use crate::bot::harness::{Exchanged, QuestionStatus};

/// A thread whose first turn ended with `First.`.
fn between_turns(steers: bool) -> Run {
	let mut run = working(steers);
	run.chunk("a1", "First.");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final("First.".into())]);
	assert!(run.client.ready());
	run
}

fn next(run: &mut Run, text: &str) -> Vec<Value> {
	let lines = run.client.next("m3", text).expect("the thread is ready");
	lines.iter().map(|line| testing::parsed(line)).collect()
}

fn lines(cancelled: Option<Exchanged>) -> Vec<Value> {
	cancelled
		.expect("a session is open")
		.lines
		.iter()
		.map(|line| testing::parsed(line))
		.collect()
}

#[test]
fn the_next_turn_prompts_the_same_session_and_answers_with_its_own_words() {
	let mut run = between_turns(false);
	let lines = next(&mut run, "again");
	assert_eq!(lines[0]["method"], "session/prompt");
	assert_eq!(lines[0]["params"]["sessionId"], SESSION);
	assert_eq!(lines[0]["params"].get("delivery"), None, "the session is quiet");
	assert!(!run.client.ready());
	assert!(run.client.next("m4", "too soon").is_none(), "a turn is under way");
	run.inserted(3, "u2");
	run.state("running");
	run.chunk("a2", "Second.");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final("Second.".into())]);
	assert!(run.client.settled());
}

#[test]
fn a_background_call_runs_on_into_the_next_turn() {
	let mut run = working(false);
	run.update(json!({"sessionUpdate": "tool_call_update", "toolCallId": "bg1",
		"title": "tests", "kind": "execute", "status": "in_progress"}));
	run.update(json!({"sessionUpdate": "tool_call_update", "toolCallId": "t1", "status": "completed"}));
	run.chunk("a1", "Started the tests.");
	run.ended("end_turn");
	next(&mut run, "results?");
	let (signals, _) =
		run.update(json!({"sessionUpdate": "tool_call_update", "toolCallId": "bg1", "status": "completed"}));
	assert!(
		matches!(
			&signals[..],
			[Signal::Step(Step {
				act: Act::End { failed: false, .. },
				..
			})]
		),
		"the call began last turn: {signals:?}"
	);
	let (signals, _) =
		run.update(json!({"sessionUpdate": "tool_call_update", "toolCallId": "t1", "status": "completed"}));
	assert!(
		matches!(
			&signals[..],
			[
				Signal::Step(Step {
					act: Act::Begin { .. },
					..
				}),
				_
			]
		),
		"an ended call is not kept: {signals:?}"
	);
}

#[test]
fn a_shared_process_does_not_project_a_previous_turns_tool_to_the_new_audience() {
	let mut run = working(false);
	assert!(run.client.separate_audience());
	run.update(from(
		"u1",
		json!({"sessionUpdate": "tool_call_update", "toolCallId": "prior",
		"title": "private work", "kind": "execute", "status": "in_progress"}),
	));
	run.update(from(
		"u1",
		json!({"sessionUpdate": "agent_message_chunk", "messageId": "prior-image",
		"content": {"type":"image","data":"AQID","mimeType":"image/png"}}),
	));
	run.chunk_from("u1", "a1", "Started.");
	run.ended("end_turn");
	assert!(run.client.separate_audience());
	next(&mut run, "another conversation");
	run.inserted(3, "u2");
	run.state("running");
	let (signals, _) = run.update(from(
		"u2",
		json!({
			"sessionUpdate": "tool_call_update", "toolCallId": "prior", "status": "completed"
		}),
	));
	assert!(signals.is_empty(), "{signals:?}");
	let (signals, _) = run.update(from(
		"u2",
		json!({
			"sessionUpdate": "agent_message_chunk", "messageId": "prior-image",
			"content": {"type":"image","data":"BAUG","mimeType":"image/png"}
		}),
	));
	assert!(signals.is_empty(), "{signals:?}");
	let (signals, _) = run.update(from(
		"u2",
		json!({
			"sessionUpdate": "agent_message_chunk", "messageId": "a1",
			"content": {"type":"text","text":"more private words"}
		}),
	));
	assert!(signals.is_empty(), "{signals:?}");
	let (signals, _) = run.update(from(
		"u2",
		json!({
			"sessionUpdate": "agent_message_chunk", "messageId": "a1",
			"content": {"type":"image","data":"AQID","mimeType":"image/png"}
		}),
	));
	assert!(signals.is_empty(), "{signals:?}");
	let (signals, _) = run.update(from(
		"u2",
		json!({
			"sessionUpdate": "tool_call_update", "toolCallId": "current",
			"kind": "execute", "title": "current work", "status": "in_progress"
		}),
	));
	assert!(signals.iter().any(|signal| matches!(signal, Signal::Step(_))));
}

#[test]
fn a_shared_turn_waits_for_the_providers_own_work_to_end() {
	let mut run = between_turns(true);
	run.state("running");
	assert!(run.client.separate_audience());
	assert!(next(&mut run, "another conversation").is_empty());
	assert!(run.chunk("ambient", "Only the previous audience.").is_empty());
	let (signals, lines) = run.ended("end_turn");
	assert!(signals.is_empty());
	assert_eq!(lines.len(), 1);
	assert_eq!(lines[0]["method"], "session/prompt");
	assert_eq!(lines[0]["params"].get("delivery"), None);

	run.inserted(3, "u2");
	run.state("running");
	run.chunk_from("u2", "a2", "For this conversation.");
	assert_eq!(
		run.ended("end_turn").0,
		[Signal::Final("For this conversation.".into())]
	);
}

#[test]
fn stopping_a_queued_shared_prompt_leaves_ambient_work_alone() {
	let mut run = between_turns(true);
	run.state("running");
	assert!(run.client.separate_audience());
	assert!(next(&mut run, "another conversation").is_empty());
	assert!(lines(run.client.cancel()).is_empty());
	assert!(
		run.client.settled(),
		"the stopped turn has no work left in the provider"
	);
	let (signals, lines) = run.ended("end_turn");
	assert!(signals.is_empty());
	assert!(lines.is_empty());
	assert!(run.client.settled());
}

#[test]
fn a_shared_turn_waits_for_its_own_prompt_echo_in_either_order() {
	for response_first in [true, false] {
		let mut run = working(false);
		run.chunk("a1", "Private answer.");
		run.ended("end_turn");
		assert!(run.client.separate_audience());
		next(&mut run, "another conversation");

		// The adapter can write a user message of its own while inserting
		// the prompt. That does not open the new audience.
		run.state("running");
		run.echo("user_message", "unrelated");
		assert!(run.chunk("other-work", "Only the previous audience.").is_empty());
		assert!(run.ended("end_turn").0.is_empty());

		if response_first {
			assert!(run.respond(3, json!({"messageId": "u2"})).0.is_empty());
		}
		run.echo("user_message_chunk", "u2");
		run.state("running");
		let words = run.chunk_from("u2", "a2", "For this conversation.");
		let (finish, _) = run.ended("end_turn");
		let said = prose("For this conversation.");
		let answered = Signal::Final("For this conversation.".into());
		if response_first {
			assert_eq!(words, [said]);
			assert_eq!(finish, [answered]);
		} else {
			assert!(words.is_empty() && finish.is_empty());
			assert!(!run.client.settled());
			assert_eq!(run.respond(3, json!({"messageId": "u2"})).0, [said, answered]);
		}
		assert!(run.client.settled());
	}
}

#[test]
fn stop_cancels_the_work_and_its_end_says_nothing() {
	let mut run = working(false);
	run.say("held");
	assert_eq!(
		lines(run.client.cancel()),
		[json!({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": SESSION}})]
	);
	assert!(!run.client.settled(), "the work runs until it reports idle");
	run.chunk("a1", "Partly.");
	let (signals, lines) = run.ended("cancelled");
	assert_eq!((signals, lines), (vec![], vec![]), "what was held is not prompted");
	assert!(run.client.settled());
	assert!(run.client.ready(), "the session stays open");
}

#[test]
fn stop_drops_a_prompt_still_being_inserted() {
	let mut run = working(true);
	let steer = run.say("and this");
	assert_eq!(steer[0]["params"]["delivery"], "steer");
	lines(run.client.cancel());
	run.respond(3, json!({"messageId": "u2"}));
	run.echo("user_message", "u2");
	run.chunk("a2", "On it.");
	let (signals, _) = run.ended("cancelled");
	assert_eq!(signals, []);
	assert!(run.client.settled());

	let mut run = working(true);
	run.say("and this");
	lines(run.client.cancel());
	let (signals, _) = run.refuse(3, -32800, "cancelled");
	assert_eq!(signals, [], "a dropped prompt needs no answer");
	run.ended("cancelled");
	assert!(run.client.ready());
}

/// A prompt a stopped turn dropped can be echoed after the next turn starts,
/// and the work it starts then answers no turn.
#[test]
fn a_late_echo_of_a_prompt_a_stopped_turn_dropped_joins_nothing() {
	let mut run = working(true);
	run.say("and this");
	lines(run.client.cancel());
	run.ended("cancelled");
	run.respond(3, json!({"messageId": "u2"}));
	assert!(run.client.ready());
	next(&mut run, "again");
	run.echo("user_message", "u2");
	run.chunk("a2", "Old.");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [], "the dropped prompt's work is no answer");
	run.inserted(4, "u3");
	run.state("running");
	run.chunk("a3", "Second.");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final("Second.".into())]);
}

#[test]
fn stop_between_turns_sends_nothing_and_before_a_session_only_the_process_stops() {
	let mut run = between_turns(false);
	assert_eq!(lines(run.client.cancel()), Vec::<Value>::new());
	assert!(run.client.ready());

	let (mut run, _) = Run::open(setup());
	assert_eq!(run.client.cancel(), None);
}

#[test]
fn a_failure_of_the_turn_keeps_the_session_and_a_crash_ends_it() {
	let mut run = working(false);
	let (signals, _) = run.ended("refusal");
	assert_eq!(
		signals,
		[Signal::Failure(
			FailureKind::Declined,
			"the agent refused the request".into()
		)]
	);
	assert!(run.client.ready());

	let mut run = working(false);
	let (signals, _) = run.ended("error");
	assert_eq!(
		signals,
		[Signal::Failure(FailureKind::Crash, "the agent's work failed".into())]
	);
	assert!(run.client.settled());
	assert!(!run.client.ready(), "the next turn starts a new process");
}

#[test]
fn closing_sends_session_close_and_settles_at_its_answer() {
	let mut run = between_turns(false);
	let close: Vec<Value> = run.client.close().iter().map(|line| testing::parsed(line)).collect();
	assert_eq!(close[0]["method"], "session/close");
	assert_eq!(close[0]["id"], 3);
	assert_eq!(close[0]["params"], json!({"sessionId": SESSION}));
	assert!(!run.client.settled());
	let (signals, _) = run.chunk_after_close();
	assert_eq!(signals, [], "updates after close say nothing");
	run.respond(3, json!({}));
	assert!(run.client.settled());
	assert!(!run.client.ready());

	let (mut run, _) = Run::open(setup());
	assert_eq!(run.client.close(), Vec::<String>::new(), "no session is open");
	assert!(run.client.settled());
}

impl Run {
	fn chunk_after_close(&mut self) -> (Vec<Signal>, Vec<Value>) {
		self.update(json!({"sessionUpdate": "agent_message_chunk", "messageId": "late",
			"content": {"type": "text", "text": "late"}}))
	}
}

#[test]
fn a_shared_question_arriving_before_the_insertion_ack_reaches_its_asker_after_the_ack() {
	let mut run = between_turns(false);
	assert!(run.client.separate_audience());
	next(&mut run, "another conversation");
	run.echo("user_message", "u2");
	run.state("requires_action");
	let (signals, lines) = run.read(json!({
		"jsonrpc": "2.0", "id": "q1", "method": "elicitation/create",
		"params": {"sessionId": SESSION, "mode": "form", "message": "Name?",
		"_meta": {"rooms.glowcap.dev:userMessageId": "u2"},
		"requestedSchema": {"type": "object", "properties": {"name": {"type": "string"}}}}
	}));
	assert!(signals.is_empty() && lines.is_empty());
	let (signals, lines) = run.respond(3, json!({"messageId": "u2"}));
	assert!(matches!(&signals[..], [Signal::Step(step)] if matches!(step.act, Act::Ask { .. })));
	assert!(lines.is_empty(), "the current asker can still answer the question");
}

#[test]
fn a_new_shared_audience_cancels_an_unscoped_pi_dialog_and_stale_root_work() {
	let mut run = between_turns(false);
	assert!(run.client.separate_audience());
	next(&mut run, "another conversation");
	let ask = |id: &str, scope: Value| {
		let mut params = json!({
			"sessionId": SESSION, "mode": "form", "message": "Prior dialog text",
			"requestedSchema": {"type": "object", "properties": {"name": {"type": "string"}}}
		});
		params
			.as_object_mut()
			.unwrap()
			.extend(scope.as_object().unwrap().clone());
		json!({"jsonrpc": "2.0", "id": id, "method": "elicitation/create", "params": params})
	};
	let cancelled = |id: &str| json!({"jsonrpc": "2.0", "id": id, "result": {"action": "cancel"}});

	// Pi can ask before acknowledging a prompt handled by an extension.
	let (signals, lines) = run.read(ask("pi-dialog", json!({})));
	assert_eq!(lines, [cancelled("pi-dialog")]);
	assert_eq!(
		signals,
		[Signal::Step(Step::of(Act::QuestionStatus(
			QuestionStatus::UnscopedInteractionCancelled
		)))]
	);
	run.inserted(3, "u2");
	run.state("running");
	for (id, scope) in [
		("duplicate", json!({})),
		("old-turn", json!({"_meta": {"rooms.glowcap.dev:userMessageId": "u1"}})),
		("unknown-tool", json!({"toolCallId": "unknown"})),
	] {
		let (signals, lines) = run.read(ask(id, scope));
		assert!(signals.is_empty(), "{signals:?}");
		assert_eq!(lines, [cancelled(id)]);
	}

	run.update(from(
		"u2",
		json!({"sessionUpdate": "tool_call_update", "toolCallId": "current",
		"kind": "execute", "title": "Current tool", "status": "pending"}),
	));
	// A dialog of the work this turn's prompt joined is asked, by its tool
	// call or by the origin the built-in adapter gives it.
	for (id, scope) in [
		("tool-dialog", json!({"toolCallId": "current"})),
		("pi-dialog-now", from("u2", json!({}))),
	] {
		let (signals, lines) = run.read(ask(id, scope));
		assert!(matches!(&signals[..], [Signal::Step(step)] if matches!(step.act, Act::Ask { .. })));
		assert!(lines.is_empty());
	}
}

#[test]
fn a_shared_approval_needs_current_work_even_if_it_would_create_its_tool_call() {
	let mut run = between_turns(false);
	assert!(run.client.separate_audience());
	next(&mut run, "another conversation");
	run.inserted(3, "u2");
	run.state("running");
	let request = |id: &str, origin: Value| {
		json!({
			"jsonrpc":"2.0", "id": id, "method":"session/request_permission",
			"params":{
				"sessionId": SESSION, "title":"Approve this read?", "_meta": origin,
				"subject":{"type":"tool_call","toolCall":{"toolCallId":"read1","kind":"read","title":"Read fixture"}},
				"options":[{"optionId":"yes","kind":"allow_once","name":"Allow"}]
			}
		})
	};
	let (signals, lines) = run.read(request("unknown-origin", json!({})));
	assert!(signals.is_empty());
	assert_eq!(lines[0]["result"]["outcome"]["outcome"], "cancelled");
	let (signals, lines) = run.read(request("this-turn", json!({"rooms.glowcap.dev:userMessageId": "u2"})));
	assert!(matches!(&signals[..], [Signal::Step(step)] if matches!(step.act, Act::Begin { .. })));
	assert_eq!(lines[0]["result"]["outcome"]["optionId"], "yes");

	let (signals, lines) = run.read(request("known-tool", json!({})));
	assert!(signals.is_empty());
	assert_eq!(lines[0]["result"]["outcome"]["optionId"], "yes");
}

#[test]
fn shared_plans_and_notices_need_a_confirmed_origin() {
	let mut run = between_turns(false);
	assert!(run.client.separate_audience());
	next(&mut run, "another conversation");
	run.inserted(3, "u2");
	run.state("running");
	let mut plan = json!({"sessionUpdate": "plan_update", "plan": {
		"type": "items", "planId": "p", "entries": [{"content": "Next step", "status": "pending"}]}});
	let mut notice = json!({"sessionUpdate": "notice", "severity": "info", "title": "Heads up"});
	for update in [&mut plan, &mut notice] {
		assert!(run.update(update.clone()).0.is_empty());
		update["_meta"] = json!({"rooms.glowcap.dev:userMessageId": "u1"});
		assert!(run.update(update.clone()).0.is_empty());
		update["_meta"] = json!({"rooms.glowcap.dev:userMessageId": "u2"});
	}
	let (signals, _) = run.update(plan);
	assert!(matches!(&signals[..], [Signal::Step(step)] if matches!(step.act, Act::Plan { .. })));
	let (signals, _) = run.update(notice);
	assert!(
		matches!(&signals[..], [Signal::Step(step)] if matches!(&step.act, Act::Raw { name, .. } if name == "notice"))
	);
}

#[test]
fn stale_or_malformed_work_stays_quarantined_when_later_frames_omit_the_origin() {
	let mut run = between_turns(false);
	assert!(run.client.separate_audience());
	next(&mut run, "another conversation");
	run.inserted(3, "u2");
	run.state("running");
	let updates = [
		json!({"sessionUpdate": "tool_call_update", "toolCallId": "late-tool",
			"kind": "execute", "title": "Earlier command", "status": "pending"}),
		json!({"sessionUpdate": "agent_message_chunk", "messageId": "late-prose",
			"content": {"type": "text", "text": "Earlier answer"}}),
		json!({"sessionUpdate": "agent_thought_chunk", "messageId": "late-thought",
			"content": {"type": "text", "text": "Earlier thought"}}),
		json!({"sessionUpdate": "subagent_update", "sessionId": "late-child", "title": "Earlier child"}),
	];
	for (index, update) in updates.into_iter().enumerate() {
		let origin = if index % 2 == 0 { json!("u1") } else { json!(3) };
		let mut tagged = update.clone();
		tagged["_meta"] = json!({"rooms.glowcap.dev:userMessageId": origin});
		assert!(run.update(tagged).0.is_empty());
		assert!(run.update(update).0.is_empty());
	}
	assert!(!run.client.owns("late-child"));

	let (signals, lines) = run.read(json!({
		"jsonrpc": "2.0", "id": "late-ask", "method": "elicitation/create",
		"params": {"sessionId": SESSION, "toolCallId": "late-tool", "mode": "form", "message": "Earlier question",
			"requestedSchema": {"type": "object", "properties": {"name": {"type": "string"}}}}
	}));
	assert!(signals.is_empty());
	assert_eq!(
		lines,
		[json!({"jsonrpc": "2.0", "id": "late-ask", "result": {"action": "cancel"}})]
	);

	let (signals, _) = run.update(json!({
		"sessionUpdate": "agent_message_chunk", "messageId": "current-prose",
		"_meta": {"rooms.glowcap.dev:userMessageId": "u2"},
		"content": {"type": "text", "text": "Current answer"}
	}));
	assert_eq!(signals, [prose("Current answer")]);
}

#[test]
fn a_question_left_waiting_when_the_work_ends_or_asked_between_turns_is_cancelled() {
	let ask = |id: &str| {
		json!({"jsonrpc": "2.0", "id": id, "method": "elicitation/create", "params": {
			"sessionId": SESSION, "mode": "form", "message": "Name?",
			"requestedSchema": {"type": "object", "properties": {"name": {"type": "string"}}}}})
	};
	let cancelled = |id: &str| json!({"jsonrpc": "2.0", "id": id, "result": {"action": "cancel"}});
	let mut run = working(false);
	let (signals, lines) = run.read(ask("q1"));
	assert!(matches!(&signals[..], [Signal::Step(step)] if matches!(step.act, Act::Ask { .. })));
	assert_eq!(lines, Vec::<Value>::new(), "the question waits while the work runs");
	let (_, lines) = run.ended("end_turn");
	assert_eq!(lines, [cancelled("q1")]);
	let (_, lines) = run.read(ask("q2"));
	assert_eq!(lines, [cancelled("q2")], "no turn is under way to answer it");
}

#[test]
fn a_subagent_session_the_parent_announced_may_ask_and_any_other_is_cancelled() {
	let request = |session: &str| {
		json!({"jsonrpc":"2.0", "id":"permission", "method":"session/request_permission",
		"params":{"sessionId":session, "title":"Approve this read?", "subject":{"type":"tool_call",
		"toolCall":{"toolCallId":"read1","kind":"read","title":"Read fixture"}}, "options":[
		{"optionId":"yes","kind":"allow_once","name":"Allow"}]}})
	};
	let mut run = working(false);
	run.update(json!({"sessionUpdate": "subagent_update", "sessionId": "c1", "title": "scout"}));
	let (signals, lines) = run.read(request("c1"));
	assert!(
		signals.is_empty(),
		"a child's tool call is not the parent's work: {signals:?}"
	);
	assert_eq!(lines[0]["result"]["outcome"]["outcome"], "selected");
	assert_eq!(lines[0]["result"]["outcome"]["optionId"], "yes");
	let (_, lines) = run.read(request("c9"));
	assert_eq!(lines[0]["result"]["outcome"]["outcome"], "cancelled");
}

#[test]
fn a_permission_request_belongs_to_its_working_session_and_its_subject_updates_the_tool_once() {
	let request = |session: &str| {
		json!({"jsonrpc":"2.0", "id":"permission", "method":"session/request_permission",
		"params":{"sessionId":session, "title":"Approve this read?", "subject":{"type":"tool_call",
		"toolCall":{"toolCallId":"read1","kind":"read","title":"Read fixture"}}, "options":[
		{"optionId":"yes","kind":"allow_once","name":"Allow"}]}})
	};
	let mut run = working(false);
	let cancel = json!({"outcome":{"outcome":"cancelled"}});
	let (signals, lines) = run.read(request("another session"));
	assert!(signals.is_empty());
	assert_eq!(lines[0]["result"], cancel);
	let (signals, lines) = run.read(request(SESSION));
	assert!(matches!(&signals[..], [Signal::Step(step)] if matches!(&step.act, Act::Begin {key,..} if key == "read1")));
	assert_eq!(lines[0]["result"]["outcome"]["optionId"], "yes");
	let (signals, _) = run.read(request(SESSION));
	assert!(signals.is_empty(), "the previous subject began the tool");
	run.ended("end_turn");
	let (signals, lines) = run.read(request(SESSION));
	assert!(signals.is_empty());
	assert_eq!(lines[0]["result"], cancel, "no turn owns an approval between runs");
}
