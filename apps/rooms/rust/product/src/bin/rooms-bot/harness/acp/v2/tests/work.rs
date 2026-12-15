//! What the agent's work says, as the run reads it: messages and thoughts by
//! id, tool calls from their first update to their end, and work begun
//! before the run.
use super::*;
use rooms_application::live::transcript::MAX_BODY_BYTES;

#[test]
fn a_replaced_message_shows_what_it_adds_and_keeps_a_rewrite_as_the_adapter_wrote_it() {
	let mut run = working(false);
	run.chunk("a1", "Hello");
	let message = |text: &str| {
		json!({"sessionUpdate": "agent_message", "messageId": "a1",
		"content": [{"type": "text", "text": text}]})
	};
	let (signals, _) = run.update(message("Hello world"));
	assert_eq!(signals, [prose(" world")]);
	let (signals, _) = run.update(message("Hello world"));
	assert_eq!(signals, []);
	let (signals, _) = run.update(message("Goodbye"));
	assert!(matches!(&signals[..], [Signal::Step(Step { act: Act::Raw { name, .. }, .. })] if name == "agent_message"));
	let (signals, _) = run.update(json!({"sessionUpdate": "agent_message", "messageId": "a1"}));
	assert_eq!(signals, [], "no content leaves the message as it was");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final("Goodbye".into())]);
}

#[test]
fn a_tool_call_begins_at_its_first_update_and_ends_once_with_all_its_content() {
	let mut run = working(false);
	run.chunk("a1", "Let me look.");
	let (signals, _) = run.update(json!({"sessionUpdate": "tool_call_update", "toolCallId": "t1",
		"title": "ls", "kind": "execute", "status": "in_progress"}));
	assert_eq!(
		signals,
		[Signal::Step(Step::of(Act::Begin {
			key: "t1".into(),
			tool: Tool::Run { command: "ls".into() }
		}))]
	);
	run.update(json!({"sessionUpdate": "tool_call_content_chunk", "toolCallId": "t1",
		"content": {"type": "content", "content": {"type": "text", "text": "a.txt"}}}));
	let (signals, _) =
		run.update(json!({"sessionUpdate": "tool_call_update", "toolCallId": "t1", "status": "completed"}));
	assert_eq!(
		signals,
		[Signal::Step(Step::of(Act::End {
			key: "t1".into(),
			failed: false,
			result: "a.txt".into(),
			cut: false
		}))]
	);
	let (signals, _) = run.update(json!({"sessionUpdate": "tool_call_update", "toolCallId": "t1", "status": "failed"}));
	assert_eq!(signals, [], "a call ends once");
	let (signals, _) =
		run.update(json!({"sessionUpdate": "tool_call_update", "toolCallId": "t2", "status": "cancelled"}));
	assert!(matches!(
		&signals[..],
		[
			_,
			Signal::Step(Step {
				act: Act::End { failed: true, .. },
				..
			})
		]
	));
	run.chunk("a2", "Found it.");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(
		signals,
		[Signal::Final("Found it.".into())],
		"what came before a tool call is a draft"
	);
}

#[test]
fn a_thought_and_a_message_may_share_an_id() {
	let mut run = working(false);
	run.update(json!({"sessionUpdate": "agent_thought_chunk", "messageId": "1",
		"content": {"type": "text", "text": "Plan."}}));
	run.chunk("1", "Done.");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final("Done.".into())]);
}

#[test]
fn a_background_call_from_before_the_run_leaves_the_answer_and_a_new_call_starts_it_again() {
	let (mut run, _) = Run::open(Setup {
		resume: Some(testing::resume(OLD)),
		..setup()
	});
	run.respond(0, initialized(false));
	run.update(json!({"sessionUpdate": "state_update", "state": "idle",
		"background": [{"type": "tool_call", "toolCallId": "bg1"}]}));
	run.respond(1, json!({}));
	run.inserted(2, "u1");
	run.state("running");
	run.chunk("a1", "Let me look.");
	run.update(json!({"sessionUpdate": "tool_call_update", "toolCallId": "t9", "status": "completed"}));
	run.chunk("a2", "Fixed.");
	let (signals, _) = run.update(json!({"sessionUpdate": "tool_call_update", "toolCallId": "bg1",
		"title": "tests", "kind": "execute", "status": "completed"}));
	assert!(matches!(
		&signals[..],
		[
			Signal::Step(Step {
				act: Act::Begin { .. },
				..
			}),
			Signal::Step(Step {
				act: Act::End { failed: false, .. },
				..
			})
		]
	));
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final("Fixed.".into())]);
}

#[test]
fn a_thought_is_reasoning_and_never_the_answer() {
	let mut run = working(false);
	let thought = |text: &str| Signal::Step(Step::of(Act::Reasoning(text.into())));
	let (signals, _) = run.update(json!({"sessionUpdate": "agent_thought_chunk", "messageId": "r1",
		"content": {"type": "text", "text": "Hmm"}}));
	assert_eq!(signals, [thought("Hmm")]);
	let (signals, _) = run.update(json!({"sessionUpdate": "agent_thought", "messageId": "r1",
		"content": [{"type": "text", "text": "Hmm, yes"}]}));
	assert_eq!(signals, [thought(", yes")]);
	run.chunk("a1", "Yes.");
	let (signals, _) = run.ended("end_turn");
	assert_eq!(signals, [Signal::Final("Yes.".into())]);
}

#[test]
fn content_past_the_cap_is_dropped_and_an_ended_call_takes_none() {
	let mut run = working(false);
	run.update(json!({"sessionUpdate": "tool_call_update", "toolCallId": "t1",
		"title": "build", "kind": "execute", "status": "in_progress"}));
	let chunk = json!({"type": "content", "content": {"type": "text", "text": "x".repeat(1000)}});
	let fits = MAX_BODY_BYTES / chunk.to_string().len();
	for _ in 0..fits + 20 {
		run.update(json!({"sessionUpdate": "tool_call_content_chunk", "toolCallId": "t1", "content": chunk}));
	}
	let small = json!({"type": "content", "content": {"type": "text", "text": "Z"}});
	run.update(json!({"sessionUpdate": "tool_call_content_chunk", "toolCallId": "t1", "content": small}));
	let (signals, _) = run.update(json!({"sessionUpdate": "tool_call_update", "toolCallId": "t1",
		"status": "completed"}));
	let [
		Signal::Step(Step {
			act: Act::End { result, cut, .. },
			..
		}),
	] = &signals[..]
	else {
		panic!("not one end: {signals:?}");
	};
	assert!(cut, "a call that dropped a chunk ends cut");
	assert_eq!(
		result.matches('x').count(),
		fits * 1000,
		"the chunks past what one body holds are not kept"
	);
	assert!(!result.contains('Z'), "a chunk after the cut changes nothing");
	let (signals, _) = run.update(json!({"sessionUpdate": "tool_call_content_chunk", "toolCallId": "t1",
		"content": chunk}));
	assert_eq!(signals, [], "an ended call takes no more content");
}

#[test]
fn a_subagent_past_the_cap_is_not_remembered() {
	let mut run = working(false);
	for number in 0..257 {
		run.update(
			json!({"sessionUpdate": "subagent_update", "sessionId": format!("c{number}"),
			"title": "scout"}),
		);
	}
	assert!(run.client.owns("c0"));
	assert!(!run.client.owns("c256"), "the one past the cap is a stranger");
}

#[test]
fn a_late_subagent_update_cannot_bring_its_question_to_the_next_audience() {
	let mut run = working(false);
	let announce = |session: &str| json!({"sessionUpdate": "subagent_update", "sessionId": session, "title": "scout"});
	let ask = |session: &str| {
		json!({"jsonrpc": "2.0", "id": session, "method": "elicitation/create", "params": {
			"sessionId": session, "mode": "form", "message": "Name?",
			"requestedSchema": {"type": "object", "properties": {"name": {"type": "string"}}}}})
	};
	run.update(announce("old-child"));
	assert!(run.client.owns("old-child"));
	run.ended("end_turn");
	assert!(run.client.separate_audience());
	run.client.next("m3", "next audience").unwrap();
	run.update(announce("pre-echo-child"));
	run.inserted(3, "u2");
	run.state("running");

	for session in ["old-child", "pre-echo-child"] {
		run.update(json!({"sessionUpdate": "subagent_update", "sessionId": session,
			"state": {"state": "idle", "stopReason": "end_turn"}}));
		let (signals, lines) = run.read(ask(session));
		assert!(signals.is_empty(), "{signals:?}");
		assert_eq!(
			lines,
			[json!({"jsonrpc": "2.0", "id": session, "result": {"action": "cancel"}})]
		);
	}

	run.update(from("u2", announce("current-child")));
	let (signals, lines) = run.read(ask("current-child"));
	assert!(matches!(&signals[..], [Signal::Step(step)] if matches!(step.act, Act::Ask { .. })));
	assert!(lines.is_empty(), "{lines:?}");
}

#[test]
fn shared_work_shows_only_steps_it_can_attribute_to_this_audience() {
	let unattributed = [
		json!({"sessionUpdate": "extension_update", "text": "earlier work"}),
		json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "earlier prose"}}),
		json!({"sessionUpdate": "agent_thought_chunk", "messageId": "",
			"content": {"type": "text", "text": "earlier thought"}}),
	];
	let mut regular = work::Work::default();
	let mut shared = work::Work::default();
	assert!(shared.separate_audience());
	for update in unattributed {
		let params = json!({"update": update});
		assert_eq!(regular.read(&params).unwrap().len(), 1, "{params}");
		assert!(shared.read(&params).unwrap().is_empty(), "{params}");
	}

	let tool = json!({"update": {"sessionUpdate": "tool_call_update",
		"toolCallId": "t1", "title": "build", "kind": "execute", "status": "in_progress"}});
	assert!(matches!(&shared.read(&tool).unwrap()[..], [Signal::Step(step)] if matches!(step.act, Act::Begin { .. })));
	let thought = json!({"update": {"sessionUpdate": "agent_thought_chunk",
		"messageId": "r1", "content": {"type": "text", "text": "Current thought."}}});
	assert_eq!(
		shared.read(&thought).unwrap(),
		[Signal::Step(Step::of(Act::Reasoning("Current thought.".into())))]
	);
	let message = json!({"update": {"sessionUpdate": "agent_message_chunk",
		"messageId": "a1", "content": {"type": "text", "text": "Current answer."}}});
	assert_eq!(shared.read(&message).unwrap(), [prose("Current answer.")]);
	assert_eq!(shared.answer(), "Current answer.");
}

#[test]
fn a_tool_calls_metadata_is_patched_key_by_key() {
	let mut work = work::Work::default();
	let update =
		|meta: Value| json!({"update": {"sessionUpdate": "tool_call_update", "toolCallId": "t1", "_meta": meta}});
	work.read(&update(json!({"a": 1, "b": 2}))).unwrap();
	work.read(&update(json!({"b": null, "c": 3}))).unwrap();
	assert_eq!(work.meta("t1"), Some(json!({"a": 1, "c": 3})));
}

/// A call that refers only to subagents the session announced hands them
/// their tasks, and their later patches name them anew. A call that refers to
/// a session never announced reads as any other tool.
#[test]
fn a_call_that_refers_to_announced_subagents_hands_them_their_tasks() {
	let mut run = working(false);
	let announce = |run: &mut Run, id: &str, title: Value| {
		run.update(
			json!({"sessionUpdate": "subagent_update", "sessionId": id, "title": title,
			"description": format!("task of {id}"), "state": {"state": "running"}}),
		)
	};
	let (signals, _) = announce(&mut run, "c1", json!("scout"));
	assert_eq!(signals, [], "an announcement is no step");
	announce(&mut run, "c2", json!("worker"));
	let refer = |ids: &[&str]| -> Vec<Value> {
		ids.iter()
			.map(|id| json!({"type": "session", "sessionId": id}))
			.collect()
	};
	let (signals, _) = run.update(json!({"sessionUpdate": "tool_call_update", "toolCallId": "t1",
		"title": "subagent", "kind": "other", "status": "in_progress", "content": refer(&["c1", "c2"])}));
	assert_eq!(
		signals,
		[Signal::Step(Step::of(Act::Begin {
			key: "t1".into(),
			tool: Tool::Agent {
				name: Some("scout, worker".into()),
				summary: None,
				task: "task of c1\n\ntask of c2".into(),
				steps_named: false,
			}
		}))]
	);
	announce(&mut run, "c1", Value::Null);
	let (signals, _) = run.update(json!({"sessionUpdate": "tool_call_update", "toolCallId": "t2",
		"title": "subagent", "kind": "other", "status": "in_progress", "content": refer(&["c1"])}));
	assert!(
		matches!(
			&signals[..],
			[Signal::Step(Step {
				act: Act::Begin {
					tool: Tool::Agent { name: None, .. },
					..
				},
				..
			})]
		),
		"a cleared title names no one: {signals:?}"
	);
	let (signals, _) = run.update(json!({"sessionUpdate": "tool_call_update", "toolCallId": "t3",
		"title": "subagent", "kind": "other", "status": "in_progress", "content": refer(&["c1", "unknown"])}));
	assert!(
		matches!(
			&signals[..],
			[Signal::Step(Step {
				act: Act::Begin {
					tool: Tool::Other { .. },
					..
				},
				..
			})]
		),
		"{signals:?}"
	);
}

/// An edit is read once its diff arrives, which an agent may send only as
/// the edit ends: the hunks of its git patch, or none when the diff names
/// the change without its text. An edit that ends without a diff is read
/// by its title.
#[test]
fn an_edit_begins_with_its_diff() {
	let mut run = working(false);
	let edit = |id: &str| {
		json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "title": "a.rs", "kind": "edit",
			"status": "in_progress", "locations": [{"path": "/w/a.rs"}]})
	};
	let (signals, _) = run.update(edit("t1"));
	assert_eq!(signals, [], "an edit waits for its diff");
	let patch = "diff --git /w/a.rs /w/a.rs\n--- /w/a.rs\n+++ /w/a.rs\n@@ -1 +1 @@\n-x\n+y\n";
	let (signals, _) = run.update(json!({"sessionUpdate": "tool_call_update", "toolCallId": "t1",
		"status": "completed", "content": [{"type": "diff", "changes": [{"operation": "modify", "path": "/w/a.rs"}],
			"patch": {"format": "git_patch", "text": patch}}]}));
	let Some(Signal::Step(Step {
		act: Act::Begin { tool, .. },
		..
	})) = signals.first()
	else {
		panic!("{signals:?}")
	};
	assert_eq!(
		*tool,
		Tool::Edit {
			path: "/w/a.rs".into(),
			edit: Edit::Patch {
				hunks: "@@ -1 +1 @@\n-x\n+y\n".into()
			}
		}
	);
	assert!(matches!(
		&signals[1..],
		[Signal::Step(Step {
			act: Act::End { failed: false, .. },
			..
		})]
	));

	run.update(edit("t2"));
	let (signals, _) = run.update(json!({"sessionUpdate": "tool_call_update", "toolCallId": "t2",
		"content": [{"type": "diff", "changes": [{"operation": "add", "path": "/w/b.rs"}]}]}));
	assert!(
		matches!(&signals[..], [Signal::Step(Step { act: Act::Begin { tool: Tool::Edit { edit: Edit::Patch { hunks }, .. }, .. }, .. })] if hunks.is_empty()),
		"{signals:?}"
	);

	run.update(edit("t3"));
	let (signals, _) =
		run.update(json!({"sessionUpdate": "tool_call_update", "toolCallId": "t3", "status": "completed"}));
	assert!(matches!(
		&signals[..],
		[
			Signal::Step(Step {
				act: Act::Begin { .. },
				..
			}),
			Signal::Step(Step {
				act: Act::End { .. },
				..
			})
		]
	));
}

/// An edit that waits for its diff begins before anything else the adapter
/// writes after it, so its step keeps its place, and before the turn ends.
#[test]
fn a_waiting_edit_begins_before_what_follows_it() {
	let mut run = working(false);
	let edit = |id: &str| {
		json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "title": "a.rs", "kind": "edit",
			"status": "in_progress", "locations": [{"path": "/w/a.rs"}]})
	};
	let begun = |signal: &Signal, id: &str| matches!(signal, Signal::Step(Step { act: Act::Begin { key, .. }, .. }) if key == id);
	run.update(edit("t1"));
	let (signals, _) = run.update(json!({"sessionUpdate": "tool_call_update", "toolCallId": "t1", "title": "a.rs"}));
	assert_eq!(signals, [], "an update of the edit itself is not after it");
	let signals = run.chunk("a1", "Done.");
	assert!(begun(&signals[0], "t1"), "{signals:?}");
	assert_eq!(signals[1..], [prose("Done.")]);
	run.update(edit("t2"));
	let (signals, _) = run.ended("end_turn");
	assert!(begun(&signals[0], "t2"), "{signals:?}");
}
