//! Work introduced on a generic shared ACP connection needs an authenticated
//! audience. The same process continues across each turn.
use super::{
	super::work::{MAX_CURRENT_TEXT_BYTES, MAX_PRIOR_BYTES, MAX_PRIOR_UPDATES, MAX_WORK_BYTES},
	*,
};

const ORIGINS: &str = "rooms.glowcap.dev:workOrigins";
const ORIGIN: &str = "rooms.glowcap.dev:userMessageId";

fn opening() -> Run {
	let (run, _) = Run::open_shared(Setup {
		foreground_only: false,
		..setup()
	});
	run
}

fn first_turn() -> Run {
	first_turn_with_steering(false)
}

fn first_turn_with_steering(steers: bool) -> Run {
	let mut run = opening();
	let mut result = initialized(steers);
	result["_meta"][ORIGINS] = json!(true);
	let (_, lines) = run.respond(0, result);
	assert_eq!(lines[0]["method"], "session/new");
	run.respond(1, json!({"sessionId": SESSION}));
	run.inserted(2, "u1");
	run.state("running");
	run
}

fn next_prompt(run: &mut Run) {
	assert!(run.client.separate_audience());
	run.client.next("m3", "Another conversation").unwrap();
}

fn question(id: &str, origin: Option<&str>, tool: Option<&str>) -> Value {
	let mut params = json!({
		"sessionId": SESSION, "mode": "form", "message": "Private question?",
		"requestedSchema": {"type": "object", "properties": {"name": {"type": "string"}}}
	});
	if let Some(origin) = origin {
		params["_meta"][ORIGIN] = json!(origin);
	}
	if let Some(tool) = tool {
		params["toolCallId"] = json!(tool);
	}
	json!({"jsonrpc": "2.0", "id": id, "method": "elicitation/create", "params": params})
}

fn current(update: Value, origin: &str) -> Value {
	let mut update = update;
	update["_meta"][ORIGIN] = json!(origin);
	update
}

#[test]
fn shared_external_adapter_declares_origins_before_any_session_opens() {
	let (signals, lines) = opening().respond(0, initialized(false));
	assert!(lines.is_empty());
	assert!(
		matches!(&signals[..], [Signal::Failure(FailureKind::UnsupportedSessionScope, detail)] if detail.contains("work origins"))
	);
}

#[test]
fn fresh_late_work_cannot_appear_after_the_new_audience_has_joined() {
	let mut run = first_turn();
	run.ended("end_turn");
	next_prompt(&mut run);
	run.inserted(3, "u2");
	run.state("running");

	assert!(run.chunk("late-message", "Late private prose.").is_empty());
	let late_tool = json!({"sessionUpdate": "tool_call_update", "toolCallId": "late-tool",
		"title": "Private tool", "kind": "execute", "status": "in_progress"});
	assert!(run.update(late_tool).0.is_empty());
	let (signals, lines) = run.read(question("late", None, Some("late-tool")));
	assert!(signals.is_empty());
	assert_eq!(lines[0]["result"]["action"], "cancel");

	let message = json!({"sessionUpdate": "agent_message_chunk", "messageId": "current",
		"content": {"type": "text", "text": "Current prose."}});
	assert_eq!(run.update(current(message, "u2")).0, [prose("Current prose.")]);
	assert_eq!(run.chunk("current", " Current patch."), [prose(" Current patch.")]);
	assert_eq!(
		run.ended("end_turn").0,
		[Signal::Final("Current prose. Current patch.".into())]
	);
}

#[test]
fn shared_reasoning_and_prose_spend_one_text_budget_across_frames() {
	let mut run = first_turn();
	let text = "é".repeat(8 * 1024);
	let frames = MAX_CURRENT_TEXT_BYTES / text.len();
	for n in 0..frames - 1 {
		let (kind, id, act) = if n % 2 == 0 {
			("agent_thought_chunk", "t", Act::Reasoning(text.clone()))
		} else {
			("agent_message_chunk", "m", Act::Prose(text.clone()))
		};
		let message = current(
			json!({"sessionUpdate": kind, "messageId": id, "content": {"type": "text", "text": text}}),
			"u1",
		);
		assert_eq!(run.update(message).0, [Signal::Step(Step::of(act))]);
	}
	// One thought ID and two copies of the message ID occupy the remaining
	// budget. Accept the Unicode text at the last complete character.
	let last = text.get(..text.floor_char_boundary(text.len() - 3)).unwrap();
	assert_eq!(run.chunk("m", last), [prose(last)]);
	assert!(matches!(
		&run.chunk("m", "é")[..],
		[Signal::Failure(FailureKind::Crash, why)] if why.contains("text or message ID limit")
	));
	assert!(run.client.settled());
	assert!(!run.client.ready());
}

#[test]
fn empty_shared_message_frames_still_spend_ids() {
	let mut run = first_turn();
	let mut empty = current(
		json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": ""}}),
		"u1",
	);
	for n in 0..MAX_PRIOR_UPDATES {
		empty["messageId"] = json!(n.to_string());
		let (signals, lines) = run.update(empty.clone());
		assert!(lines.is_empty());
		assert!(!signals.iter().any(|signal| matches!(signal, Signal::Failure(..))));
	}
	empty["messageId"] = json!("one-too-many");
	assert!(matches!(
		&run.update(empty).0[..],
		[Signal::Failure(FailureKind::Crash, why)] if why.contains("text or message ID limit")
	));
}

#[test]
fn shared_tool_updates_bound_retained_fields_and_release_replaced_work() {
	let mut run = first_turn();
	let size = crate::bot::runner::MAX_LINE_BYTES / 2;
	let patch = |id: &str, raw: Value, status: &str| {
		current(
			json!({"sessionUpdate":"tool_call_update", "toolCallId":id,
				"kind":"execute", "status":status, "_meta":{"raw":raw}}),
			"u1",
		)
	};
	let raw = json!("x".repeat(size));
	assert!(
		!run.update(patch("replaceable", raw.clone(), "in_progress"))
			.0
			.is_empty()
	);
	for _ in 0..MAX_WORK_BYTES / size {
		assert!(
			run.update(patch("replaceable", raw.clone(), "in_progress"))
				.0
				.is_empty()
		);
	}
	run.update(patch("replaceable", Value::Null, "completed"));
	for id in 0..MAX_WORK_BYTES / size - 1 {
		assert!(
			!run.update(patch(&id.to_string(), raw.clone(), "in_progress"))
				.0
				.is_empty()
		);
	}
	let (signals, _) = run.update(patch("over", raw, "in_progress"));
	assert!(matches!(
		&signals[..],
		[Signal::Failure(FailureKind::Crash, why)] if why.contains("active tool or subagent work limit")
	));
	assert!(run.client.settled());
}

#[test]
fn shared_tool_updates_bound_completed_calls_before_the_audience_changes() {
	let mut run = first_turn();
	let completed = |id: usize| {
		current(
			json!({"sessionUpdate":"tool_call_update", "toolCallId":id.to_string(),
				"kind":"execute", "status":"completed"}),
			"u1",
		)
	};
	for id in 0..MAX_PRIOR_UPDATES {
		assert_eq!(run.update(completed(id)).0.len(), 2);
	}
	assert!(matches!(
		&run.update(completed(MAX_PRIOR_UPDATES)).0[..],
		[Signal::Failure(FailureKind::Crash, why)] if why.contains("active tool or subagent work limit")
	));
}

#[test]
fn an_echo_first_steer_keeps_its_dialog_and_output_after_insertion() {
	let mut run = first_turn_with_steering(true);
	let steer = run.say("and this");
	assert_eq!(steer[0]["params"]["delivery"], "steer");
	let message = |id: &str, text: &str, origin: &str| {
		current(
			json!({"sessionUpdate": "agent_message_chunk", "messageId": id,
			"content": {"type": "text", "text": text}}),
			origin,
		)
	};
	assert_eq!(
		run.update(message("first", "Before the echo.", "u1")).0,
		[prose("Before the echo.")],
	);
	run.echo("user_message", "u2");
	let (signals, lines) = run.update(message("steer", "After the echo.", "u2"));
	assert!(signals.is_empty() && lines.is_empty());
	let (signals, lines) = run.read(question("steer-question", Some("u2"), None));
	assert!(signals.is_empty() && lines.is_empty());

	let (signals, lines) = run.respond(3, json!({"messageId": "u2"}));
	assert!(lines.is_empty());
	assert!(matches!(&signals[..], [words, Signal::Step(ask)]
		if *words == prose("After the echo.") && matches!(ask.act, Act::Ask { .. })));
	assert_eq!(
		run.chunk("steer", " After confirmation."),
		[prose(" After confirmation.")]
	);
	assert_eq!(
		run.ended("end_turn").0.first(),
		Some(&Signal::Final(
			"Before the echo.\n\nAfter the echo. After confirmation.".into()
		)),
	);
}

#[test]
fn a_shared_steer_waits_for_the_preceding_insertion_reply() {
	let mut run = first_turn_with_steering(true);
	assert_eq!(run.say("second")[0]["id"], 3);
	assert!(run.say("third").is_empty());
	run.echo("user_message", "unrelated");
	let current_output = current(
		json!({"sessionUpdate": "agent_message_chunk", "messageId": "first",
			"content": {"type": "text", "text": "Still the first prompt."}}),
		"u1",
	);
	assert!(run.update(current_output).0.is_empty());
	run.echo("user_message", "u2");
	let (signals, lines) = run.respond(3, json!({"messageId": "u2"}));
	assert_eq!(signals, [prose("Still the first prompt.")]);
	assert_eq!(lines[0]["id"], 4);
	assert_eq!(lines[0]["params"]["delivery"], "steer");
	run.inserted(4, "u3");
	assert_eq!(
		run.ended("end_turn").0,
		[Signal::Final("Still the first prompt.".into())]
	);
	assert!(run.client.settled());
}

#[test]
fn stopping_a_shared_turn_cancels_its_buffered_dialog_and_discards_queued_steers() {
	let mut run = first_turn_with_steering(true);
	assert_eq!(run.say("second")[0]["id"], 3);
	assert!(run.say("third").is_empty());
	run.echo("user_message", "u2");
	assert_eq!(
		run.read(question("stopped-question", Some("u2"), None)),
		(Vec::new(), Vec::new())
	);

	let stopped = run.client.cancel().unwrap();
	assert!(stopped.signals.is_empty());
	let replies: Vec<Value> = stopped
		.lines
		.iter()
		.map(|line| serde_json::from_str(line).unwrap())
		.collect();
	assert_eq!(replies.len(), 2);
	assert_eq!(replies[0]["method"], "session/cancel");
	assert_eq!(replies[1]["id"], "stopped-question");
	assert_eq!(replies[1]["result"]["action"], "cancel");
	assert_eq!(run.respond(3, json!({"messageId": "u2"})), (Vec::new(), Vec::new()));
	assert_eq!(run.ended("cancelled"), (Vec::new(), Vec::new()));
	assert!(run.client.settled());
}

#[test]
fn buffering_cancels_unowned_requests_and_replays_an_attributed_request_and_its_withdrawal() {
	let mut run = first_turn();
	run.ended("end_turn");
	next_prompt(&mut run);
	run.echo("user_message", "u2");
	run.state("requires_action");
	for (id, origin) in [("unknown", None), ("stale", Some("u1"))] {
		let (signals, lines) = run.read(question(id, origin, None));
		assert!(
			!signals
				.iter()
				.any(|signal| matches!(signal, Signal::Step(step) if matches!(step.act, Act::Ask { .. })))
		);
		assert_eq!(lines[0]["id"], id);
		assert_eq!(lines[0]["result"]["action"], "cancel");
	}
	let mut child = question("unknown-child", Some("u2"), None);
	child["params"]["sessionId"] = json!("child");
	let (signals, lines) = run.read(child);
	assert!(signals.is_empty());
	assert_eq!(lines[0]["result"]["action"], "cancel");

	let (signals, lines) = run.read(question("current", Some("u2"), None));
	assert!(signals.is_empty() && lines.is_empty());
	let (signals, lines) = run.read(json!({"jsonrpc":"2.0", "method":"$/cancel_request",
		"params": {"requestId": "current"}}));
	assert!(signals.is_empty() && lines.is_empty());
	let (signals, lines) = run.respond(3, json!({"messageId": "u2"}));
	assert!(matches!(&signals[..], [Signal::Step(ask), Signal::Step(settled)]
		if matches!(ask.act, Act::Ask { .. }) && matches!(settled.act, Act::Settled { .. })));
	assert_eq!(lines[0]["id"], "current");
	assert_eq!(lines[0]["error"]["code"], -32800);
}

#[test]
fn stopped_work_declines_new_requests_for_its_previously_active_tool() {
	let mut run = first_turn();
	let tool = json!({"sessionUpdate": "tool_call_update", "toolCallId": "owned",
		"title": "Current tool", "kind": "execute", "status": "in_progress"});
	run.update(current(tool, "u1"));
	assert!(run.client.cancel().is_some());
	assert!(!run.client.settled());
	let (signals, lines) = run.read(question("after-stop", None, Some("owned")));
	assert!(signals.is_empty());
	assert_eq!(lines[0]["result"]["action"], "cancel");
	run.ended("cancelled");
	assert!(run.client.ready());
}

#[test]
fn a_shared_turn_stops_when_stale_updates_exhaust_the_prior_id_budget() {
	let mut run = first_turn();
	let stale = |id: &str| {
		current(
			json!({"sessionUpdate": "agent_thought_chunk", "messageId": id}),
			"stale",
		)
	};
	for id in 0..MAX_PRIOR_UPDATES {
		assert!(run.update(stale(&id.to_string())).0.is_empty());
	}
	assert!(run.update(stale("0")).0.is_empty());

	let (signals, lines) = run.update(stale("one more"));
	assert!(lines.is_empty());
	assert!(matches!(&signals[..], [Signal::Failure(FailureKind::Crash, detail)]
		if detail.contains("prior ACP work IDs")));
	assert!(!run.client.ready());
}

#[test]
fn open_background_resume_and_quarantine_share_one_byte_budget() {
	let mut work = Work::default();
	assert!(work.separate_audience());
	let bytes_per_id = MAX_PRIOR_BYTES / 4;
	let background = |range: std::ops::Range<usize>| {
		json!({"background": range.map(|i| json!({
		"type": "tool_call",
		"toolCallId": i.to_string().repeat(bytes_per_id),
	})).collect::<Vec<_>>()})
	};
	assert!(work.listed(&background(0..2), true).is_ok());
	assert!(work.listed(&background(2..3), false).is_ok());
	assert!(work.listed(&background(0..3), false).is_ok());
	let current = "2".repeat(bytes_per_id);
	assert!(!work.prior_call(&current));
	assert!(work.separate_audience());
	assert!(work.prior_call(&current));
	let thought = json!({"sessionUpdate": "agent_thought", "messageId": "t".repeat(bytes_per_id)});
	assert!(work.quarantine(&thought).is_ok());
	assert!(work.quarantine(&thought).is_ok());

	let over = json!({"sessionUpdate": "tool_call_update", "toolCallId": "one more"});
	assert!(work.quarantine(&over).is_err());
	assert!(!work.prior_call("one more"));
}

#[test]
fn an_open_shared_session_bounds_its_background_snapshots() {
	let mut run = first_turn();
	let listed = |id: usize| {
		json!({"sessionUpdate":"state_update","state":"running",
		"background":[{"type":"tool_call","toolCallId":id.to_string()}]})
	};
	for id in 0..MAX_PRIOR_UPDATES {
		assert!(run.update(listed(id)).0.is_empty());
	}
	assert!(run.update(listed(0)).0.is_empty());
	let (signals, _) = run.update(listed(MAX_PRIOR_UPDATES));
	assert!(matches!(&signals[..], [Signal::Failure(FailureKind::Crash, _)]));
	assert!(!run.client.ready());
}
