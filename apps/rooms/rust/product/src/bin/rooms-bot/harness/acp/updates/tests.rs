//! How each `session/update` that keeps no record reads as steps, and what a
//! tool call's fields say.
use super::*;
use serde_json::json;

fn read(update: Value) -> Vec<Signal> {
	signals(&json!({"sessionId": "s", "update": update}))
}

fn steps(acts: Vec<Act>) -> Vec<Signal> {
	acts.into_iter().map(|act| Signal::Step(Step::of(act))).collect()
}

#[test]
fn message_and_thought_chunks_are_prose_and_reasoning_deltas() {
	assert_eq!(
		read(json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Hel"}})),
		steps(vec![Act::Prose("Hel".into())])
	);
	assert_eq!(
		read(json!({"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "hmm"}})),
		steps(vec![Act::Reasoning {
			message: None,
			text: "hmm".into()
		}])
	);
}

#[test]
fn a_chunk_that_holds_no_text_is_kept_as_the_adapter_wrote_it() {
	let update = json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "image", "data": "", "mimeType": "image/png"}});
	assert_eq!(
		read(update.clone()),
		steps(vec![Act::Raw {
			name: "agent_message_chunk".into(),
			line: update.to_string()
		}])
	);
}

#[test]
fn a_tool_call_reads_its_subject_from_its_kind() {
	let call = |kind: &str| {
		let fields = json!({"toolCallId": "t", "title": "ls -la", "name": "Ls", "kind": kind,
			"locations": [{"path": "/w/a.rs"}], "rawInput": {"dir": "w"}});
		tool(&fields)
	};
	assert_eq!(call("read"), Tool::Read { path: "/w/a.rs".into() });
	assert_eq!(
		call("execute"),
		Tool::Run {
			command: "ls -la".into()
		}
	);
	assert_eq!(
		call("search"),
		Tool::Search {
			pattern: "ls -la".into()
		}
	);
	assert_eq!(
		call("fetch"),
		Tool::Fetch {
			target: "ls -la".into()
		}
	);
	for kind in ["edit", "think"] {
		assert_eq!(
			call(kind),
			Tool::Other {
				name: "Ls".into(),
				input: "{\"dir\":\"w\"}".into()
			},
			"{kind}"
		);
	}
	assert_eq!(
		tool(&json!({"toolCallId": "t", "title": "x"})),
		Tool::Other {
			name: "x".into(),
			input: String::new()
		}
	);
}

#[test]
fn a_tool_call_ends_where_its_status_says_it_finished_with_its_text() {
	let update = |status: &str| {
		json!({"toolCallId": "t", "status": status,
			"content": [{"type": "content", "content": {"type": "text", "text": "a"}},
				{"type": "diff", "changes": [{"operation": "modify", "path": "/w/a.rs"}]},
				{"type": "content", "content": {"type": "text", "text": "b"}}]})
	};
	assert_eq!(ended(&update("in_progress"), false), None);
	assert_eq!(
		ended(&update("completed"), false),
		Some(Act::End {
			key: "t".into(),
			failed: false,
			result: "a\nb".into(),
			cut: false
		})
	);
	assert_eq!(
		ended(&update("completed"), true),
		Some(Act::End {
			key: "t".into(),
			failed: false,
			result: "a\nb".into(),
			cut: true
		}),
		"a cut call ends cut"
	);
	for status in ["failed", "cancelled"] {
		assert_eq!(
			ended(&update(status), false),
			Some(Act::End {
				key: "t".into(),
				failed: true,
				result: "a\nb".into(),
				cut: false
			}),
			"{status}"
		);
	}
}

#[test]
fn a_plan_is_the_checklist_and_one_with_an_unknown_status_is_kept_whole() {
	let entries = json!([
		{"content": "read", "priority": "high", "status": "completed"},
		{"content": "write", "priority": "low", "status": "in_progress"},
		{"content": "test", "priority": "low", "status": "pending"},
	]);
	let items = vec![
		Item {
			text: "read".into(),
			state: ItemState::Done,
		},
		Item {
			text: "write".into(),
			state: ItemState::Active,
		},
		Item {
			text: "test".into(),
			state: ItemState::Pending,
		},
	];
	assert_eq!(
		read(json!({"sessionUpdate": "plan_update", "plan": {"type": "items", "planId": "p", "entries": entries}})),
		steps(vec![Act::Plan(items)])
	);
	let odd = json!({"sessionUpdate": "plan_update",
		"plan": {"type": "items", "planId": "p", "entries": [{"content": "x", "priority": "low", "status": "blocked"}]}});
	assert!(matches!(
		read(odd).as_slice(),
		[Signal::Step(Step {
			act: Act::Raw { .. },
			..
		})]
	));
}

#[test]
fn a_notice_is_kept_by_its_title() {
	assert_eq!(
		read(json!({"sessionUpdate": "notice", "severity": "warning", "title": "Context compacted"})),
		steps(vec![Act::Raw {
			name: "notice".into(),
			line: "Context compacted".into()
		}])
	);
}

#[test]
fn the_threads_own_updates_and_the_askers_words_yield_nothing() {
	for name in [
		"user_message_chunk",
		"user_message",
		"state_update",
		"replay_complete",
		"available_commands_update",
		"config_option_update",
		"cursor_update",
		"session_info_update",
		"usage_update",
		"compaction_update",
		"compaction_summary_chunk",
		"plan_removed",
	] {
		assert_eq!(read(json!({"sessionUpdate": name})), Vec::new(), "{name}");
	}
}

#[test]
fn an_update_this_version_does_not_define_is_kept_as_the_adapter_wrote_it() {
	let update = json!({"sessionUpdate": "_vendor_thing", "x": 1});
	assert_eq!(
		read(update.clone()),
		steps(vec![Act::Raw {
			name: "_vendor_thing".into(),
			line: update.to_string()
		}])
	);
	assert_eq!(signals(&json!({"sessionId": "s"})), Vec::new());
}
