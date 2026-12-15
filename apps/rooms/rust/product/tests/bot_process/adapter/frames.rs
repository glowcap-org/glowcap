//! Lines over the frame limit, from the client and from each of the
//! harness's streams: what the adapter skips, what it refuses, and what ends
//! the session.
use super::*;

#[test]
fn the_adapter_accepts_a_full_frame_and_refuses_one_more_byte_before_eof() {
	let mut adapter = Adapter::start("bot-adapter-frame", false);
	let limit = 4 * 1024 * 1024;
	let init = json!({"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": 2}});
	let mut frame = init.to_string().into_bytes();
	frame.resize(limit - 1, b' ');
	frame.push(b'\n');
	adapter.input.as_mut().unwrap().write_all(&frame).unwrap();
	assert_eq!(adapter.until(0)[0]["result"]["protocolVersion"], 2);

	frame.resize(limit + 1, b' ');
	frame[limit - 1] = b' ';
	adapter.input.as_mut().unwrap().write_all(&frame).unwrap();
	assert!(matches!(
		adapter.output.recv_timeout(Duration::from_secs(5)),
		Err(mpsc::RecvTimeoutError::Disconnected)
	));
	let (status, stderr) = adapter.end();
	assert!(!status.success());
	assert!(
		stderr.contains("reading the ACP client") && stderr.contains("frame limit"),
		"{stderr}"
	);
}

/// A shell line that writes a `head`, five million bytes, and a `tail`.
fn oversized(head: &str, tail: &str) -> String {
	format!("printf '%s' '{head}'; head -c 5000000 /dev/zero | tr '\\0' x; echo '{tail}'")
}

/// A harness stdout line over the frame limit may be the line a prompt waits
/// on, so when the plug needs its body the harness is gone for that reason:
/// the prompt is refused with it, and the adapter's process fails with it.
#[test]
fn a_harness_stdout_line_over_the_frame_limit_ends_the_harness_with_its_cause() {
	let sent = r#"		echo "{\"id\":\"$id\",\"type\":\"response\",\"command\":\"prompt\""#;
	let script = writing(sent, &oversized(r#"{"type":"response","pad":""#, r#""}"#), true);
	let mut adapter = Adapter::with_program("bot-adapter-long-stdout", false, &script);
	assert_eq!(adapter.open()["result"]["sessionId"], SESSION);
	let prompt = json!({"sessionId": SESSION, "prompt": [{"type": "text", "text": "say pong"}]});
	adapter.request(2, "session/prompt", prompt);
	let answered = adapter.until(2).pop().unwrap();
	let message = answered["error"]["message"].as_str().unwrap_or_default();
	assert!(
		message.contains(r#"a "response" line longer than the"#) && message.contains("bytes the adapter reads"),
		"{answered}"
	);
	let (status, after, last) = adapter.exits();
	assert_eq!(status.code(), Some(1), "{status}");
	assert!(
		last.starts_with("rooms bot: ") && last.contains("bytes the adapter reads"),
		"{last}"
	);
	assert_eq!(after, Vec::<Value>::new(), "the adapter wrote more after the refusal");
}

/// A Pi run's last record holds every message the run added, which passes
/// the frame limit when a tool read an image. The plug reads nothing from
/// it, so the prompt ends with its answer.
#[test]
fn a_run_record_over_the_frame_limit_ends_the_prompt_normally() {
	let ended =
		r#"		echo '{"type":"agent_end","willRetry":false,"messages":[{"role":"assistant","stopReason":"stop"}]}'"#;
	let script = writing(
		ended,
		&oversized(
			r#"{"type":"agent_end","willRetry":false,"messages":[{"role":"toolResult","content":""#,
			r#""}]}"#,
		),
		false,
	);
	let mut adapter = Adapter::with_program("bot-adapter-long-run-record", false, &script);
	adapter.open();
	let prompt = json!({"sessionId": SESSION, "prompt": [{"type": "text", "text": "say pong"}]});
	adapter.request(2, "session/prompt", prompt);
	assert_eq!(adapter.until(2).pop().unwrap()["result"]["messageId"], "u1");
	let updates = adapter.updates_until(|update| update["sessionUpdate"] == "usage_update");
	assert!(
		updates.contains(&json!({"sessionUpdate": "state_update", "state": "idle", "stopReason": "end_turn"})),
		"{updates:?}"
	);
}

/// A tool's end over the frame limit ends its call with a note in place of
/// its output, and the prompt goes on to its end.
#[test]
fn a_tool_end_over_the_frame_limit_ends_its_call_cut() {
	let begun = r#"		echo '{"type":"agent_start"}'"#;
	let started =
		r#"echo '{"type":"tool_execution_start","toolCallId":"t1","toolName":"bash","args":{"command":"ls"}}'"#;
	let end = oversized(
		r#"{"type":"tool_execution_end","result":{"content":[{"type":"text","text":""#,
		r#""}]},"toolCallId":"t1","isError":false}"#,
	);
	let script = writing(
		begun,
		&format!("echo '{{\"type\":\"agent_start\"}}'\n\t\t{started}\n\t\t{end}"),
		false,
	);
	let mut adapter = Adapter::with_program("bot-adapter-long-tool-end", false, &script);
	adapter.open();
	let prompt = json!({"sessionId": SESSION, "prompt": [{"type": "text", "text": "say pong"}]});
	adapter.request(2, "session/prompt", prompt);
	adapter.until(2);
	let updates = adapter.updates_until(|update| update["sessionUpdate"] == "usage_update");
	let ended = updates
		.iter()
		.find(|update| update["sessionUpdate"] == "tool_call_update" && update["status"] == "completed")
		.unwrap_or_else(|| panic!("{updates:?}"));
	assert_eq!(ended["toolCallId"], "t1");
	let text = ended["content"][0]["content"]["text"].as_str().unwrap_or_default();
	assert!(text.contains("longer than the adapter reads"), "{ended}");
	assert!(
		updates.contains(&json!({"sessionUpdate": "state_update", "state": "idle", "stopReason": "end_turn"})),
		"{updates:?}"
	);
}

/// A harness stderr line over the frame limit carries only diagnostics, so
/// it is skipped, noted on the adapter's standard error, and the prompt ends.
#[test]
fn a_harness_stderr_line_over_the_frame_limit_is_skipped_and_noted() {
	let oversized = r#"head -c 5000000 /dev/zero | tr '\0' x >&2; echo >&2"#;
	let sent = r#"		echo "{\"id\":\"$id\",\"type\":\"response\",\"command\":\"prompt\""#;
	let script = PI.replace(sent, &format!("\t\t{oversized}\n{sent}"));
	assert_ne!(script, PI);
	let mut adapter = Adapter::with_program("bot-adapter-long-stderr", false, &script);
	assert_eq!(adapter.open()["result"]["sessionId"], SESSION);
	adapter.request(
		2,
		"session/prompt",
		json!({"sessionId": SESSION, "prompt": [{"type": "text", "text": "say pong"}]}),
	);
	let updates = adapter.updates_until(|update| update["sessionUpdate"] == "usage_update");
	assert!(
		updates
			.iter()
			.any(|update| update["sessionUpdate"] == "agent_message_chunk" && update["content"]["text"] == "pong"),
		"{updates:?}"
	);
	let (status, stderr) = adapter.end();
	assert!(status.success(), "{stderr}");
	assert!(
		stderr.contains("bytes, longer than the adapter reads, was skipped)"),
		"{stderr}"
	);
}
