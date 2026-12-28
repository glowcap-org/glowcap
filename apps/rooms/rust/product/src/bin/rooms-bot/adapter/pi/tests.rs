//! The Pi plug against Pi's own records: what it starts, what it asks first,
//! and how each recording reads in the profile's terms.
use super::*;
use crate::bot::{
	adapter::plug::{NO_SERVERS, System, SystemMode},
	harness::{Extensions, Permission, Prepare, Scanner},
};
use serde_json::json;
use std::path::Path;

const STEERED: &str = include_str!("../../../../../tests/bot_harness/pi/steered.jsonl");
const REFUSED: &str = include_str!("../../../../../tests/bot_harness/pi/refused.jsonl");
const EXTENSION: &str = include_str!("../../../../../tests/bot_harness/pi/extension.jsonl");

const SESSION: &str = "01a228ee-a0cd-77d6-898a-c0fdec6f5c4b";

fn options(extensions: Extensions) -> Options {
	Options {
		permission: Permission::Full,
		extensions,
		sessions: Some("/s/pi/c1".into()),
		..Options::default()
	}
}

fn pi(extensions: Extensions) -> Pi {
	Pi::new(options(extensions), None)
}

fn open(resume: Option<&str>) -> Open {
	Open {
		cwd: "/w/c1".into(),
		system: Some(System {
			text: "be brief".into(),
			mode: SystemMode::Append,
		}),
		resume: resume.map(str::to_owned),
		servers: json!([]),
		client: json!({}),
	}
}

fn words(start: &Start) -> Vec<String> {
	start
		.args
		.iter()
		.map(|arg| arg.to_string_lossy().into_owned())
		.collect()
}

fn read(pi: &mut Pi, line: Value) -> Out {
	pi.read(&line.to_string())
}

fn answered(id: &str, command: &str, data: Value) -> Value {
	json!({"id": id, "type": "response", "command": command, "success": true, "data": data})
}

/// Pi answers what the plug asks first, with two models of one provider and
/// three thinking levels.
fn opened(pi: &mut Pi) -> Value {
	let model = json!({"provider": "example", "id": "fast", "name": "Fast"});
	let state = json!({"sessionId": SESSION, "model": model, "thinkingLevel": "low"});
	let models = json!({"models": [model, {"provider": "example", "id": "deep", "name": "Deep"}]});
	let mut events = Vec::new();
	events.extend(read(pi, answered("state", "get_state", state)).events);
	events.extend(read(pi, answered("models", "get_available_models", models)).events);
	events.extend(
		read(
			pi,
			answered(
				"levels",
				"get_available_thinking_levels",
				json!({"levels": ["off", "low", "high"]}),
			),
		)
		.events,
	);
	match &events[..] {
		[Event::Opened { session, options, .. }] => {
			assert_eq!(session, SESSION);
			options.clone()
		}
		other => panic!("{other:?}"),
	}
}

/// A recording as the plug would read it: each response answers the id the
/// plug gave its command, and each prompt's answer is in the order sent.
/// The recordings keep no message starts, so the user message of each
/// prompt is read in its place: at the first turn's start for a prompt that
/// started work, and at the next turn's start for the text a `queue_update`
/// added.
fn replayed(pi: &mut Pi, recording: &str, prompts: &[(u64, &str)]) -> Out {
	let mut prompts = prompts.iter();
	let mut started = Vec::new();
	let mut queued = Vec::new();
	let mut queue = 0;
	let mut out = Out::default();
	let mut absorb = |read: Out| {
		out.events.extend(read.events);
		out.lines.extend(read.lines);
	};
	for text in recording.lines() {
		let mut line: Value = serde_json::from_str(text).unwrap();
		match (str_at(&line, "/type"), str_at(&line, "/command")) {
			(Some("response"), Some("get_state")) => continue,
			(Some("response"), Some("prompt")) => {
				let (token, prompt) = prompts.next().unwrap();
				line["id"] = json!(format!("prompt-{token}"));
				if str_at(&line, "/data/disposition") == Some("started") {
					started.push(prompt.to_string());
				}
			}
			(Some("queue_update"), _) => {
				let steering = line["steering"].as_array().unwrap();
				if steering.len() > queue {
					queued.push(steering.last().unwrap().as_str().unwrap().to_owned());
				}
				queue = steering.len();
			}
			(Some("turn_start"), _) => {
				absorb(read(pi, line));
				for prompt in started.drain(..).chain(queued.drain(..)) {
					absorb(pi.read(&inserted(&prompt)));
				}
				continue;
			}
			_ => {}
		}
		absorb(read(pi, line));
	}
	out
}

fn updates(events: &[Event]) -> Vec<&Value> {
	events
		.iter()
		.filter_map(|event| match event {
			Event::Update(update) => Some(update),
			_ => None,
		})
		.collect()
}

#[test]
fn pi_starts_in_the_session_directory_and_continues_the_session_named() {
	let start = pi(Extensions::None).start(&open(None)).unwrap();
	assert_eq!(start.program, "pi");
	assert_eq!(start.cwd, Path::new("/w/c1"));
	let mut expected: Vec<String> = [
		"--mode",
		"rpc",
		"--session-dir",
		"/s/pi/c1",
		"--append-system-prompt",
		"be brief",
	]
	.map(str::to_owned)
	.into();
	let installed = pi(Extensions::Installed).start(&open(None)).unwrap();
	assert_eq!(words(&installed), expected);
	expected.extend(NOTHING_INSTALLED.map(str::to_owned));
	assert_eq!(words(&start), expected);
	let asked: Vec<Value> = start
		.lines
		.iter()
		.map(|line| serde_json::from_str(line).unwrap())
		.collect();
	assert_eq!(
		asked,
		[
			json!({"id": "state", "type": "get_state"}),
			json!({"id": "models", "type": "get_available_models"}),
			json!({"id": "levels", "type": "get_available_thinking_levels"}),
			json!({"id": "commands", "type": "get_commands"}),
		]
	);
	let resumed = pi(Extensions::None).start(&open(Some(SESSION))).unwrap();
	assert_eq!(words(&resumed)[4..6], ["--session".to_owned(), SESSION.to_owned()]);
}

#[test]
fn a_session_that_is_not_a_uuid_and_a_safe_run_are_refused_before_pi_starts() {
	let refused = pi(Extensions::None).start(&open(Some("--tools=bash"))).unwrap_err();
	assert_eq!(refused.code, rpc::RESOURCE_NOT_FOUND);
	let mut safe = Pi::new(Options::default(), None);
	let refused = safe.start(&open(None)).unwrap_err();
	assert!(refused.message.contains("--permission full"), "{refused:?}");
	assert!(Pi::supports(Permission::Full).is_ok());
}

/// Pi has no MCP client, so the session's one server reaches it by the
/// extension the plug writes beside the sessions. The registration travels
/// in the environment with the server's own variables, and the server loads
/// nothing installed when the run loads nothing installed.
#[test]
fn a_sessions_server_reaches_pi_by_the_extension_the_plug_writes() {
	let servers = json!([{"name": "glowcap_rooms", "command": "/opt/glowcap", "args": ["apps", "rooms", "bot", "mcp"],
		"env": [{"name": "GLOWCAP_ROOMS_TURN", "value": "/t"}]}]);
	for extensions in [Extensions::None, Extensions::Installed] {
		let start = pi(extensions)
			.start(&Open {
				servers: servers.clone(),
				..open(None)
			})
			.unwrap();
		let file = Path::new("/s/pi/c1/rooms-mcp.js");
		assert_eq!(
			start.prepare,
			[Prepare::File {
				at: file.into(),
				contents: include_str!("rooms-mcp.js").into(),
			}]
		);
		let args = words(&start);
		assert!(
			args.windows(2)
				.any(|pair| pair == ["--extension", "/s/pi/c1/rooms-mcp.js"]),
			"{args:?}"
		);
		let env = |name: &str| {
			start
				.env
				.iter()
				.find(|(variable, _)| variable == name)
				.map(|(_, value)| value.to_string_lossy().into_owned())
		};
		assert_eq!(env("GLOWCAP_ROOMS_TURN").as_deref(), Some("/t"));
		let registration: Value = serde_json::from_str(&env("GLOWCAP_ROOMS_MCP").unwrap()).unwrap();
		assert_eq!(registration["name"], "glowcap_rooms");
		assert_eq!(registration["command"], "/opt/glowcap");
		assert_eq!(registration["args"], json!(["apps", "rooms", "bot", "mcp"]));
		assert_eq!(registration["isolated"], extensions == Extensions::None);
	}
	let two = json!([servers[0], servers[0]]);
	let refused = pi(Extensions::None)
		.start(&Open {
			servers: two,
			..open(None)
		})
		.unwrap_err();
	assert_eq!(refused.code, rpc::INVALID_PARAMS);
	let http = json!([{"type": "http", "name": "x", "url": "https://rooms.example"}]);
	let refused = pi(Extensions::None)
		.start(&Open {
			servers: http,
			..open(None)
		})
		.unwrap_err();
	assert_eq!(refused.code, rpc::INVALID_PARAMS);
}

/// A check-in runs Pi with no session, no tools, and nothing installed, and
/// its system prompt in place of Pi's.
#[test]
fn a_check_in_runs_pi_with_nothing_but_its_system_prompt() {
	let mut check_in = Pi::new(
		Options {
			check_in: true,
			..options(Extensions::Installed)
		},
		None,
	);
	let start = check_in
		.start(&Open {
			system: Some(System {
				text: "check in".into(),
				mode: SystemMode::Override,
			}),
			..open(None)
		})
		.unwrap();
	let mut expected: Vec<String> = [
		"--mode",
		"rpc",
		"--no-session",
		"--no-tools",
		"--exclude-tools",
		"*",
		"--no-themes",
		"--no-context-files",
		"--system-prompt",
		"check in",
	]
	.map(str::to_owned)
	.into();
	expected.extend(NOTHING_INSTALLED.map(str::to_owned));
	assert_eq!(words(&start), expected);
	assert!(start.prepare.is_empty() && start.env.is_empty());
}

/// A check-in cannot hold a session to continue or an MCP server, so it
/// refuses both before Pi starts.
#[test]
fn a_check_in_refuses_a_session_to_continue_and_any_server() {
	let mut check_in = Pi::new(
		Options {
			check_in: true,
			..options(Extensions::Installed)
		},
		None,
	);
	let resumed = check_in.start(&open(Some(SESSION))).unwrap_err();
	assert_eq!(resumed, Refusal::new(rpc::INVALID_PARAMS, start::FRESH_CHECK_IN));
	let servers = json!([{"name": "glowcap_rooms", "command": "/opt/glowcap", "args": []}]);
	let served = check_in.start(&Open { servers, ..open(None) }).unwrap_err();
	assert_eq!(served, Refusal::new(rpc::INVALID_PARAMS, NO_SERVERS));
}

/// Recorded with a second prompt sent while the first one's command ran.
/// Pi starts the first and queues the second, which is taken when Pi
/// inserts it. Its reasoning and text arrive as chunks of messages the plug
/// names, its command is a tool call, and it settles once.
#[test]
fn prompts_steer_and_the_work_reads_as_updates() {
	let mut pi = pi(Extensions::None);
	opened(&mut pi);
	assert_eq!(pi.prompt(1, "first").lines, [sent(1, "first")]);
	assert!(pi.prompt(2, "second").lines.is_empty(), "Pi has not answered prompt 1");
	let out = replayed(&mut pi, STEERED, &[(1, "first"), (2, "second")]);
	let events = out.events;
	let taken: Vec<u64> = events
		.iter()
		.filter_map(|event| match event {
			Event::Taken(token) => Some(*token),
			_ => None,
		})
		.collect();
	assert_eq!(taken, [1, 2]);
	let idle: Vec<&Event> = events.iter().filter(|event| matches!(event, Event::Idle(_))).collect();
	assert!(matches!(idle[..], [Event::Idle(Stop::EndTurn)]), "{events:?}");
	let reported = updates(&events);
	let calls: Vec<&&Value> = reported
		.iter()
		.filter(|update| str_at(update, "/sessionUpdate") == Some("tool_call_update"))
		.collect();
	assert_eq!(calls[0]["kind"], "execute");
	assert_eq!(calls[0]["title"], "sleep 4");
	assert_eq!(calls[1]["status"], "completed");
	let thought = reported
		.iter()
		.find(|update| str_at(update, "/sessionUpdate") == Some("agent_thought_chunk"))
		.unwrap();
	assert_eq!(thought["content"]["text"], "The");
	let said: String = reported
		.iter()
		.filter(|update| str_at(update, "/sessionUpdate") == Some("agent_message_chunk"))
		.filter_map(|update| str_at(update, "/content/text"))
		.collect();
	assert!(said.contains("finished") && said.contains("steered"), "{said:?}");
	let named = |kind: &str| -> std::collections::BTreeSet<&str> {
		reported
			.iter()
			.filter(|update| str_at(update, "/sessionUpdate") == Some(kind))
			.filter_map(|update| str_at(update, "/messageId"))
			.collect()
	};
	let (messages, thoughts) = (named("agent_message_chunk"), named("agent_thought_chunk"));
	assert_eq!(messages.len(), 1, "a message's chunks share its id: {messages:?}");
	assert!(messages.is_disjoint(&thoughts), "{messages:?} {thoughts:?}");
	assert_eq!(out.lines, [sent(2, "second"), command("stats", "get_session_stats")]);
	let usage = json!({"contextUsage": {"tokens": 1200, "contextWindow": 200000, "percent": 0.6}});
	let out = read(&mut pi, answered("stats", "get_session_stats", usage));
	assert_eq!(
		updates(&out.events),
		[&json!({"sessionUpdate": "usage_update", "used": 1200, "size": 200000})]
	);
}

/// Recorded with no credential for the model's provider. Pi stays up and
/// refuses the prompt, and the refusal names a missing sign-in.
#[test]
fn a_refused_prompt_is_refused_with_its_reason() {
	let mut pi = pi(Extensions::None);
	opened(&mut pi);
	pi.prompt(1, "hello");
	let events = replayed(&mut pi, REFUSED, &[(1, "hello")]).events;
	let [Event::Refused(1, refusal)] = &events[..] else {
		panic!("{events:?}");
	};
	assert_eq!(refusal.code, rpc::AUTH_REQUIRED);
	assert_eq!(refusal.message, "No API key found for anthropic.");
}

/// Recorded from an extension's command that tells its client something and
/// then asks it to confirm, to choose, and to type. Each dialog is a
/// question, and Pi says the prompt was handled because no run began.
#[test]
fn an_extensions_dialogs_are_questions_and_its_notices_are_notices() {
	let mut pi = pi(Extensions::Installed);
	opened(&mut pi);
	pi.prompt(1, "/check");
	let events = replayed(&mut pi, EXTENSION, &[(1, "/check")]).events;
	let asked: Vec<(&str, &Value)> = events
		.iter()
		.filter_map(|event| match event {
			Event::Ask { key, method, params } => {
				assert_eq!(*method, "elicitation/create");
				Some((key.as_str(), params))
			}
			_ => None,
		})
		.collect();
	assert_eq!(asked.len(), 3);
	assert_eq!(asked[0].1["message"], "Allow this command?");
	assert_eq!(
		asked[0].1["requestedSchema"]["properties"]["answer"]["description"],
		"git push origin example"
	);
	assert_eq!(
		asked[1].1["requestedSchema"]["properties"]["answer"]["enum"],
		json!(["main", "dev"])
	);
	assert_eq!(
		asked[2].1["requestedSchema"]["properties"]["answer"],
		json!({"type": "string"})
	);
	assert_eq!(
		updates(&events)[0],
		&json!({"sessionUpdate": "notice", "severity": "info", "title": "Checking before the change"})
	);
	assert!(matches!(
		&events[events.len() - 2..],
		[Event::Taken(1), Event::Idle(Stop::EndTurn)]
	));

	let accept = |answer: &str| json!({"action": "accept", "content": {"answer": answer}});
	let response = |line: &str| serde_json::from_str::<Value>(line).unwrap();
	let confirmed = pi.answer(asked[0].0, Some(&accept("yes")));
	assert_eq!(
		response(&confirmed.lines[0]),
		json!({"type": "extension_ui_response", "id": asked[0].0, "confirmed": true})
	);
	let chosen = pi.answer(asked[1].0, Some(&accept("dev")));
	assert_eq!(response(&chosen.lines[0])["value"], "dev");
	let cancelled = pi.answer(asked[2].0, Some(&json!({"action": "cancel"})));
	assert_eq!(
		response(&cancelled.lines[0]),
		json!({"type": "extension_ui_response", "id": asked[2].0, "cancelled": true})
	);
	assert!(
		pi.answer(asked[2].0, None).lines.is_empty(),
		"a dialog is answered once"
	);
	// A request that sets something only a terminal shows says nothing.
	let status = r#"{"type":"extension_ui_request","id":"s","method":"setStatus","statusKey":"k","statusText":"busy"}"#;
	assert!(pi.read(status).events.is_empty());
}

/// A run that failed settles with its failure, and one that was aborted
/// settles cancelled.
#[test]
fn a_run_settles_failed_or_cancelled() {
	let mut pi = pi(Extensions::None);
	opened(&mut pi);
	pi.read(r#"{"type":"agent_start"}"#);
	pi.read(r#"{"type":"auto_retry_end","success":false,"finalError":"529: overloaded"}"#);
	let out = pi.read(r#"{"type":"agent_settled"}"#);
	let [Event::Idle(Stop::Failed(refusal))] = &out.events[..] else {
		panic!("{:?}", out.events);
	};
	assert_eq!(refusal.kind.as_deref(), Some("overloaded"));
	pi.read(r#"{"type":"agent_start"}"#);
	let out = pi.read(r#"{"type":"agent_settled","aborted":true}"#);
	assert!(matches!(&out.events[..], [Event::Idle(Stop::Cancelled)]));
}

/// A failed model call is read from the message that reports it, and a
/// retry that begins clears it. The record that ends a run is not read.
#[test]
fn a_failed_model_call_is_read_from_its_message() {
	let mut pi = pi(Extensions::None);
	opened(&mut pi);
	let errored = json!({"role": "assistant", "stopReason": "error", "errorMessage": "529: overloaded"});
	let failed = json!({"type": "message_end", "message": errored});
	let ended = |retry: bool| json!({"type": "agent_end", "willRetry": retry, "messages": [errored]});
	let settled = |pi: &mut Pi| pi.read(r#"{"type":"agent_settled"}"#).events;
	pi.read(r#"{"type":"agent_start"}"#);
	read(&mut pi, failed.clone());
	read(&mut pi, ended(false));
	let events = settled(&mut pi);
	let [Event::Idle(Stop::Failed(refusal))] = &events[..] else {
		panic!("{events:?}");
	};
	assert_eq!(refusal.kind.as_deref(), Some("overloaded"));
	pi.read(r#"{"type":"agent_start"}"#);
	read(&mut pi, failed);
	read(&mut pi, ended(true));
	pi.read(r#"{"type":"agent_start"}"#);
	assert!(matches!(&settled(&mut pi)[..], [Event::Idle(Stop::EndTurn)]));
	pi.read(r#"{"type":"agent_start"}"#);
	read(&mut pi, ended(false));
	assert!(
		matches!(&settled(&mut pi)[..], [Event::Idle(Stop::EndTurn)]),
		"an agent_end alone reports no failure"
	);
}

/// A tool that reports while it runs shows its call still under way, and
/// a report of a tool that is not running says nothing.
#[test]
fn a_running_tools_report_shows_its_call_under_way() {
	let mut pi = pi(Extensions::None);
	opened(&mut pi);
	let report = |key: &str| {
		json!({"type": "tool_execution_update", "toolCallId": key, "toolName": "bash",
			"args": {"command": "make"}, "partialResult": {"content": [{"type": "text", "text": "built"}]}})
	};
	assert!(read(&mut pi, report("k")).events.is_empty());
	let start =
		json!({"type": "tool_execution_start", "toolCallId": "k", "toolName": "bash", "args": {"command": "make"}});
	read(&mut pi, start);
	let out = read(&mut pi, report("k"));
	assert_eq!(updates(&out.events), [&records::running("k")]);
	let end = json!({"type": "tool_execution_end", "toolCallId": "k", "isError": false, "result": {}});
	read(&mut pi, end);
	assert!(read(&mut pi, report("k")).events.is_empty());
}

/// A record too long to read goes on when the plug needs only its top
/// level: a tool's end, cut, and a record the plug does not read. One whose
/// body the plug needs, or with no type, cannot.
#[test]
fn a_record_too_long_to_read_goes_on_only_when_its_top_level_is_enough() {
	let skipped = |line: Value| {
		let mut scanner = Scanner::default();
		scanner.feed(line.to_string().as_bytes());
		scanner.finish()
	};
	let mut pi = pi(Extensions::None);
	opened(&mut pi);
	let start =
		json!({"type": "tool_execution_start", "toolCallId": "k", "toolName": "bash", "args": {"command": "ls"}});
	read(&mut pi, start);
	let end = json!({"type": "tool_execution_end", "toolCallId": "k", "isError": true, "result": {}});
	let out = pi.skipped(&skipped(end)).expect("a tool's end goes on");
	let reported = updates(&out.events);
	assert_eq!(reported[0]["status"], "failed", "{reported:?}");
	assert_eq!(reported[0]["content"][0]["content"]["text"], records::CUT);
	let ended = json!({"type": "agent_end", "messages": [], "willRetry": false});
	assert!(pi.skipped(&skipped(ended)).is_some_and(|out| out.events.is_empty()));
	assert!(
		pi.skipped(&skipped(json!({"type": "message_end", "message": {}})))
			.is_some()
	);
	assert!(pi.skipped(&skipped(json!({"type": "response", "id": "x"}))).is_none());
	assert!(pi.skipped(&skipped(json!({"type": "tool_execution_end"}))).is_none());
	assert!(pi.skipped(&skipped(json!({"id": "x"}))).is_none());
}

/// The user message Pi inserts a steer as.
fn inserted(text: &str) -> String {
	json!({"type": "message_start", "message": {"role": "user", "content": [{"type": "text", "text": text}]}})
		.to_string()
}

/// The line that gives Pi the prompt `text` under `token`.
fn sent(token: u64, text: &str) -> String {
	lines::line(
		&json!({"id": format!("prompt-{token}"), "type": "prompt", "message": text, "streamingBehavior": "steer"}),
	)
}

mod settings;
mod steers;

/// Pi's dialogs past the most that wait for the client are cancelled at
/// once by their id, and the dialogs before them still wait.
#[test]
fn a_dialog_past_the_most_that_wait_is_cancelled() {
	let mut pi = pi(Extensions::Installed);
	opened(&mut pi);
	let confirm = |id: &str| {
		json!({"type": "extension_ui_request", "id": id, "method": "confirm", "title": "Allow?", "message": "x"})
			.to_string()
	};
	let ids: Vec<String> = (0..MAX_ASKS).map(|n| format!("d{n}")).collect();
	for id in &ids {
		let asked = pi.read(&confirm(id));
		assert!(asked.lines.is_empty(), "{id}");
		assert!(
			matches!(&asked.events[..], [Event::Ask { key, .. }] if key == id),
			"{id}"
		);
	}
	let past = pi.read(&confirm("past"));
	assert_eq!(past.events, []);
	let refused: Vec<Value> = past
		.lines
		.iter()
		.map(|line| serde_json::from_str(line).unwrap())
		.collect();
	assert_eq!(
		refused,
		[json!({"type": "extension_ui_response", "id": "past", "cancelled": true})]
	);
	for id in &ids {
		assert_eq!(pi.answer(id, None).lines.len(), 1, "{id} still waits");
	}
}
