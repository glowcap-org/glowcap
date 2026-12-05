//! The bot's own adapter as a process: `rooms-bot adapter pi` speaks the
//! bot's ACP profile on its standard input and output and runs a stand-in
//! `pi` found on `PATH`, which answers as the rpc recordings under
//! `tests/bot_harness/pi/` do. A session opens with Pi's settings, a prompt
//! runs to its end, the session closes, and a Pi that exits fails what waits
//! on it with the reason it gave.
use rooms_testing::scratch::Scratch;
use serde_json::{Value, json};
use std::{
	io::{BufRead, BufReader, Write},
	path::Path,
	process::{Child, ChildStdin, Command, Stdio},
	sync::mpsc::{self, Receiver},
	time::Duration,
};

const SESSION: &str = "01a228ee-a0cd-77d6-898a-c0fdec6f5c4b";

/// A stand-in for `pi --mode rpc`. It records its arguments, answers what
/// the plug asks first, and runs a prompt to its end. With `PI_DIES` set it
/// says it has no key and exits instead of taking a prompt.
const PI: &str = r#"#!/bin/sh
printf '%s\n' "$@" > "$PI_ARGS"
while IFS= read -r line; do
	id=$(printf '%s' "$line" | sed -n 's/^{"id":"\([^"]*\)".*/\1/p')
	case "$line" in
	*'"type":"get_state"'*)
		echo '{"id":"state","type":"response","command":"get_state","success":true,"data":{"sessionId":"SESSION","model":{"provider":"example","id":"fast","name":"Fast"},"thinkingLevel":"off"}}' ;;
	*'"type":"get_available_models"'*)
		echo '{"id":"models","type":"response","command":"get_available_models","success":true,"data":{"models":[{"provider":"example","id":"fast","name":"Fast"}]}}' ;;
	*'"type":"get_available_thinking_levels"'*)
		echo '{"id":"levels","type":"response","command":"get_available_thinking_levels","success":true,"data":{"levels":["off"]}}' ;;
	*'"type":"get_commands"'*)
		echo '{"id":"commands","type":"response","command":"get_commands","success":true,"data":{"commands":[]}}' ;;
	*'"type":"get_session_stats"'*)
		echo '{"id":"stats","type":"response","command":"get_session_stats","success":true,"data":{"contextUsage":{"tokens":12,"contextWindow":1000}}}' ;;
	*'"type":"prompt"'*)
		if [ -n "$PI_DIES" ]; then
			echo 'No API key found for example.' >&2
			exit 1
		fi
		echo "{\"id\":\"$id\",\"type\":\"response\",\"command\":\"prompt\",\"success\":true,\"data\":{\"disposition\":\"started\"}}"
		echo '{"type":"agent_start"}'
		echo '{"type":"message_start","message":{"role":"assistant"}}'
		echo '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"pong"}}'
		echo '{"type":"message_end","message":{"role":"assistant","stopReason":"stop"}}'
		echo '{"type":"agent_end","willRetry":false,"messages":[{"role":"assistant","stopReason":"stop"}]}'
		echo '{"type":"agent_settled"}' ;;
	esac
done
echo 'pi read its last line' >&2
"#;

struct Adapter {
	child: Child,
	input: Option<ChildStdin>,
	output: Receiver<Value>,
	_scratch: Scratch,
	args: std::path::PathBuf,
	cwd: String,
}

impl Adapter {
	fn start(label: &str, dies: bool) -> Self {
		Self::with_program(label, dies, PI)
	}

	fn with_program(label: &str, dies: bool, script: &str) -> Self {
		let scratch = Scratch::create(label);
		let bin = scratch.join("bin");
		std::fs::create_dir(&bin).unwrap();
		let pi = bin.join("pi");
		std::fs::write(&pi, script.replace("SESSION", SESSION)).unwrap();
		std::fs::set_permissions(&pi, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
		let cwd = scratch.join("work");
		std::fs::create_dir(&cwd).unwrap();
		let path = format!("{}:{}", bin.display(), std::env::var("PATH").unwrap_or_default());
		let args = scratch.join("pi-args");
		let mut command = Command::new(env!("CARGO_BIN_EXE_rooms-bot"));
		command
			.args(["adapter", "pi", "--sessions"])
			.arg(scratch.join("sessions"))
			.args(["--permission", "full"])
			.env("PATH", path)
			.env("PI_ARGS", &args)
			.stdin(Stdio::piped())
			.stdout(Stdio::piped())
			.stderr(Stdio::piped());
		if dies {
			command.env("PI_DIES", "1");
		}
		let mut child = command.spawn().unwrap();
		let (send, output) = mpsc::channel();
		let stdout = child.stdout.take().unwrap();
		std::thread::spawn(move || {
			for line in BufReader::new(stdout).lines() {
				let Ok(line) = line else { return };
				if send.send(serde_json::from_str(&line).unwrap()).is_err() {
					return;
				}
			}
		});
		Self {
			input: child.stdin.take(),
			child,
			output,
			cwd: cwd.display().to_string(),
			args,
			_scratch: scratch,
		}
	}

	fn send(&mut self, message: Value) {
		let input = self.input.as_mut().unwrap();
		writeln!(input, "{message}").unwrap();
		input.flush().unwrap();
	}

	fn request(&mut self, id: u64, method: &str, params: Value) {
		self.send(json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}));
	}

	/// The lines the adapter writes until the answer to request `id`, that
	/// answer last.
	fn until(&self, id: u64) -> Vec<Value> {
		let mut read = Vec::new();
		loop {
			let line = self
				.output
				.recv_timeout(Duration::from_secs(20))
				.unwrap_or_else(|_| panic!("no answer to {id} after {read:?}"));
			let answered = line["id"] == id && line.get("method").is_none();
			read.push(line);
			if answered {
				return read;
			}
		}
	}

	/// The session updates the adapter writes until one `ends` holds of.
	fn updates_until(&self, ends: impl Fn(&Value) -> bool) -> Vec<Value> {
		let mut read = Vec::new();
		loop {
			let line = self
				.output
				.recv_timeout(Duration::from_secs(20))
				.unwrap_or_else(|_| panic!("no end after {read:?}"));
			let update = line["params"]["update"].clone();
			let done = ends(&update);
			read.push(update);
			if done {
				return read;
			}
		}
	}

	fn open(&mut self) -> Value {
		self.request(0, "initialize", json!({"protocolVersion": 2, "capabilities": {}}));
		let initialized = self.until(0);
		assert_eq!(initialized[0]["result"]["protocolVersion"], 2, "{initialized:?}");
		let system = json!({"mode": "append", "content": [{"type": "text", "text": "be brief"}]});
		self.request(
			1,
			"session/new",
			json!({"cwd": self.cwd, "mcpServers": [], "systemPrompt": system}),
		);
		self.until(1).pop().unwrap()
	}

	/// End the adapter's input and wait for it to exit, with what it wrote to
	/// standard error.
	fn end(mut self) -> (std::process::ExitStatus, String) {
		drop(self.input.take());
		let status = self.child.wait().unwrap();
		let mut stderr = String::new();
		std::io::Read::read_to_string(&mut self.child.stderr.take().unwrap(), &mut stderr).unwrap();
		(status, stderr)
	}
}

#[test]
fn a_prompt_runs_through_the_adapter_and_pi_ends_with_its_input() {
	let mut adapter = Adapter::start("bot-adapter-pi", false);
	let opened = adapter.open();
	assert_eq!(opened["result"]["sessionId"], SESSION, "{opened}");
	assert_eq!(opened["result"]["configOptions"][0]["currentValue"], "example/fast");
	let args = std::fs::read_to_string(&adapter.args).unwrap();
	let args: Vec<&str> = args.lines().collect();
	for expected in [
		&["--mode", "rpc"][..],
		&["--append-system-prompt", "be brief"],
		&["--no-extensions"],
	] {
		assert!(
			args.windows(expected.len()).any(|window| window == expected),
			"{expected:?} in {args:?}"
		);
	}
	assert!(Path::new(&adapter.cwd).is_dir());

	let prompt = json!({"sessionId": SESSION, "prompt": [{"type": "text", "text": "say pong"}]});
	adapter.request(2, "session/prompt", prompt);
	let answered = adapter.until(2);
	assert!(
		answered
			.iter()
			.any(|line| line["params"]["update"]["sessionUpdate"] == "user_message"),
		"{answered:?}"
	);
	assert_eq!(answered.last().unwrap()["result"]["messageId"], "u1");
	let updates = adapter.updates_until(|update| update["sessionUpdate"] == "usage_update");
	let said: Vec<&Value> = updates
		.iter()
		.filter(|update| update["sessionUpdate"] == "agent_message_chunk")
		.map(|update| &update["content"]["text"])
		.collect();
	assert_eq!(said, [&json!("pong")]);
	assert!(updates.contains(&json!({"sessionUpdate": "state_update", "state": "idle", "stopReason": "end_turn"})));

	adapter.request(3, "session/close", json!({"sessionId": SESSION}));
	assert_eq!(adapter.until(3).pop().unwrap()["result"], json!({}));
	let (status, stderr) = adapter.end();
	assert!(status.success(), "{status} {stderr}");
	assert!(
		stderr.contains("pi read its last line"),
		"Pi passes its standard error through: {stderr}"
	);
}

/// A Pi that exits fails the prompt that waits on it with the reason it
/// wrote, and every later prompt with the same reason. The adapter outlives
/// it until its client lets it go.
#[test]
fn a_pi_that_exits_fails_the_prompt_with_its_reason() {
	let mut adapter = Adapter::start("bot-adapter-pi-dies", true);
	adapter.open();
	adapter.request(
		2,
		"session/prompt",
		json!({"sessionId": SESSION, "prompt": [{"type": "text", "text": "x"}]}),
	);
	let refused = adapter.until(2).pop().unwrap();
	assert_eq!(
		refused["error"]["code"], -32000,
		"a missing key asks for a sign-in: {refused}"
	);
	assert!(
		refused["error"]["message"].as_str().unwrap().contains("No API key"),
		"{refused}"
	);
	adapter.request(
		3,
		"session/prompt",
		json!({"sessionId": SESSION, "prompt": [{"type": "text", "text": "x"}]}),
	);
	let again = adapter.until(3).pop().unwrap();
	assert_eq!(again["error"], refused["error"], "{again}");
	let (status, _) = adapter.end();
	assert!(status.success(), "{status}");
}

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

/// `PI` with `line` written in place of `at`, or before it when `before`.
fn writing(at: &str, line: &str, before: bool) -> String {
	let with = if before {
		format!("\t\t{line}\n{at}")
	} else {
		format!("\t\t{line}")
	};
	let script = PI.replace(at, &with);
	assert_ne!(script, PI);
	script
}

/// A harness stdout line over the frame limit may be the line a prompt waits
/// on, so when the plug needs its body the harness is gone for that reason:
/// the prompt and every later one are refused with it, and the adapter keeps
/// serving its client.
#[test]
fn a_harness_stdout_line_over_the_frame_limit_ends_the_harness_with_its_cause() {
	let sent = r#"		echo "{\"id\":\"$id\",\"type\":\"response\",\"command\":\"prompt\""#;
	let script = writing(sent, &oversized(r#"{"type":"response","pad":""#, r#""}"#), true);
	let mut adapter = Adapter::with_program("bot-adapter-long-stdout", false, &script);
	assert_eq!(adapter.open()["result"]["sessionId"], SESSION);
	let prompt = json!({"sessionId": SESSION, "prompt": [{"type": "text", "text": "say pong"}]});
	adapter.request(2, "session/prompt", prompt.clone());
	let answered = adapter.until(2).pop().unwrap();
	let message = answered["error"]["message"].as_str().unwrap_or_default();
	assert!(
		message.contains(r#"a "response" line longer than the"#) && message.contains("bytes the adapter reads"),
		"{answered}"
	);
	adapter.request(3, "session/prompt", prompt);
	let refused = adapter.until(3).pop().unwrap();
	assert_eq!(refused["error"]["message"], answered["error"]["message"], "{refused}");
	assert!(adapter.child.try_wait().unwrap().is_none(), "the adapter ended");
	let (status, stderr) = adapter.end();
	assert!(status.success(), "{stderr}");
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

#[test]
fn a_client_line_that_is_not_json_gets_a_parse_error_and_the_adapter_keeps_serving() {
	let mut adapter = Adapter::start("bot-adapter-unreadable", false);
	adapter.input.as_mut().unwrap().write_all(b"not json\n").unwrap();
	let answer = adapter
		.output
		.recv_timeout(Duration::from_secs(5))
		.expect("a line the adapter cannot read is answered");
	assert_eq!(answer["id"], Value::Null, "{answer}");
	assert_eq!(answer["error"]["code"], -32700, "{answer}");
	adapter.request(0, "initialize", json!({"protocolVersion": 2, "capabilities": {}}));
	assert_eq!(adapter.until(0)[0]["result"]["protocolVersion"], 2);
	let (status, stderr) = adapter.end();
	assert!(status.success(), "{stderr}");
}

#[test]
fn a_harness_that_closes_its_pipes_and_outlives_eof_is_reaped_at_the_deadline() {
	let script = format!("{PI}\nexec >/dev/null 2>&1\nexec sleep 12\n");
	let mut adapter = Adapter::with_program("bot-adapter-exit-deadline", false, &script);
	assert_eq!(adapter.open()["result"]["sessionId"], SESSION);
	let start = std::time::Instant::now();
	let (status, stderr) = adapter.end();
	assert!(status.success(), "{stderr}");
	assert!(
		start.elapsed() < Duration::from_secs(9),
		"the adapter waited out the harness's sleep"
	);
}

#[test]
fn client_eof_starts_shutdown_while_a_harness_has_stopped_reading_its_input() {
	// The fourth startup answer opens the session. Keep both output pipes open
	// but stop reading input before the first prompt arrives.
	let script = PI.replace("commands\":[]}}' ;;", "commands\":[]}}' ; exec sleep 12 ;;");
	assert_ne!(script, PI);
	let mut adapter = Adapter::with_program("bot-adapter-write-deadline", false, &script);
	assert_eq!(adapter.open()["result"]["sessionId"], SESSION);
	adapter.request(
		2,
		"session/prompt",
		json!({"sessionId":SESSION,"prompt":[{"type":"text","text":"x".repeat(512 * 1024)}]}),
	);
	let start = std::time::Instant::now();
	let (status, stderr) = adapter.end();
	assert!(status.success(), "{stderr}");
	assert!(
		start.elapsed() < Duration::from_secs(9),
		"a stalled write delayed shutdown"
	);
}
