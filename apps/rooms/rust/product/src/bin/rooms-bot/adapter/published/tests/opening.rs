//! How the relay opens a session on a published adapter: the handshake
//! and what it refuses, the mode it confirms, and the system prompt.
use super::*;

/// Each published adapter's answer to `initialize`, recorded from
/// `claude-agent-acp` 0.117.1 and `codex-acp` 2.15.0.
pub(super) const RECORDED: [(&str, &str); 2] = [
	(
		"claude-agent-acp",
		include_str!("../../../../../../tests/bot_harness/acp/claude-agent-acp-0.117.1.initialize.jsonl"),
	),
	(
		"codex-acp",
		include_str!("../../../../../../tests/bot_harness/acp/codex-acp-2.15.0.initialize.jsonl"),
	),
];

/// The plug starts the adapter with its own `initialize`, which carries the
/// client's capabilities, and opens the session with the instructions and
/// servers once the adapter offers them.
#[test]
fn the_plug_initializes_then_opens_the_session() {
	let mut plug = plug();
	let servers = json!([{"name": "rooms", "command": "/bin/rooms", "args": [], "env": []}]);
	let start = plug.start(&open(None, servers.clone())).unwrap();
	assert_eq!(start.program, "claude-agent-acp");
	assert!(start.args.is_empty());
	assert_eq!(start.env, launch().env);
	assert_eq!(start.prepare, launch().prepare);
	assert_eq!(start.cwd, PathBuf::from("/w"));
	let initialize = &parsed(&start.lines)[0];
	assert_eq!(initialize["method"], "initialize");
	assert_eq!(initialize["params"]["protocolVersion"], 2);
	assert_eq!(
		initialize["params"]["capabilities"],
		json!({"elicitation": {"form": {}}})
	);
	let opening = parsed(&read(&mut plug, answer(0, offering())).lines);
	assert_eq!(opening[0]["method"], "session/new");
	assert_eq!(
		opening[0]["params"],
		json!({"cwd": "/w", "mcpServers": servers, "systemPrompt": handshake::system_prompt("be brief", false),
			"configOptions": [{"configId": "mode", "type": "id", "value": ASKED}]})
	);
	let opened = read(&mut plug, answer(1, session()));
	assert_eq!(
		opened.events,
		[Event::Opened {
			session: SESSION.into(),
			options: handed_on(),
			commands: None,
		}]
	);
}

/// A resume names its session, and an answer that names none keeps it. A
/// missing session is refused as the adapter refused it.
#[test]
fn a_resume_continues_the_session_asked_for() {
	let mut plug = plug();
	plug.start(&open(Some(SESSION), json!([]))).unwrap();
	let opening = parsed(&read(&mut plug, answer(0, offering())).lines);
	assert_eq!(opening[0]["method"], "session/resume");
	assert_eq!(opening[0]["params"]["sessionId"], SESSION);
	let early = read(&mut plug, state("idle"));
	assert_eq!(
		early.events,
		[Event::State(json!({"sessionUpdate": "state_update", "state": "idle"}))]
	);
	let opened = read(&mut plug, answer(1, json!({"configOptions": modes(ASKED)})));
	assert_eq!(
		opened.events,
		[Event::Opened {
			session: SESSION.into(),
			options: handed_on(),
			commands: None,
		}]
	);

	let mut plug = self::plug();
	plug.start(&open(Some("gone"), json!([]))).unwrap();
	read(&mut plug, answer(0, offering()));
	let missing = read(&mut plug, refusal(1, rpc::RESOURCE_NOT_FOUND, "no such session"));
	assert_eq!(
		missing.events,
		[Event::NotOpened(Refusal::new(
			rpc::RESOURCE_NOT_FOUND,
			"no such session"
		))]
	);
}

/// The session does not open on an adapter that speaks another version,
/// offers no sessions, takes no instructions, or starts no MCP servers it
/// is given, nor when its answer names no session.
#[test]
fn an_adapter_that_cannot_hold_the_session_is_refused() {
	let refused = |line: Value, servers: Value| {
		let mut plug = plug();
		plug.start(&open(None, servers)).unwrap();
		let out = read(&mut plug, line);
		assert!(out.lines.is_empty(), "{out:?}");
		match &out.events[..] {
			[Event::NotOpened(refusal)] => refusal.clone(),
			other => panic!("{other:?}"),
		}
	};
	let old = refused(
		answer(0, json!({"protocolVersion": 1, "capabilities": {"session": {}}})),
		json!([]),
	);
	assert_eq!(old.code, rpc::UNSUPPORTED_VERSION);
	assert_eq!(
		old.message,
		"the adapter speaks ACP version 1, and the bot speaks version 2"
	);
	assert_eq!(
		refused(answer(0, json!({"protocolVersion": 2, "capabilities": {}})), json!([])),
		Refusal::new(rpc::INVALID_PARAMS, handshake::NO_SESSIONS)
	);
	assert_eq!(
		refused(answer(0, initialized(json!({"mcp": {"stdio": {}}}))), json!([])),
		Refusal::new(rpc::INVALID_PARAMS, handshake::NO_SYSTEM_PROMPT)
	);
	assert_eq!(
		refused(
			answer(0, initialized(json!({"systemPrompt": {}}))),
			json!([{"name": "rooms"}])
		),
		Refusal::new(rpc::INVALID_PARAMS, NO_SERVERS)
	);
	assert_eq!(
		refused(refusal(0, rpc::AUTH_REQUIRED, "sign in"), json!([])),
		Refusal::new(rpc::AUTH_REQUIRED, "sign in"),
		"the adapter's own refusal"
	);

	let mut plug = plug();
	plug.start(&open(None, json!([]))).unwrap();
	read(&mut plug, answer(0, offering()));
	let nameless = read(&mut plug, answer(1, json!({})));
	assert_eq!(
		nameless.events,
		[Event::NotOpened(Refusal::new(
			rpc::INTERNAL_ERROR,
			handshake::NO_SESSION_ID
		))]
	);
}

/// A run the agent's module refused is refused before the adapter starts,
/// in the module's words, and a session given servers is refused when the
/// run takes none.
#[test]
fn a_refused_run_and_servers_the_run_takes_none_of_are_refused_before_the_adapter_starts() {
	let mut refused = Published::new(Err("no such run".into()));
	let refusal = refused.start(&open(None, json!([]))).unwrap_err();
	assert_eq!(refusal, Refusal::new(rpc::INVALID_PARAMS, "no such run"));
	let mut bare = Published::new(Ok(Launch {
		servers: false,
		..launch()
	}));
	let refusal = bare.start(&open(None, json!([{"name": "rooms"}]))).unwrap_err();
	assert_eq!(refusal, Refusal::new(rpc::INVALID_PARAMS, NO_SERVERS));
}

/// The session asks for its mode and the module's options, and opens only
/// when the adapter reports the mode asked: an adapter skips an option it
/// refuses.
#[test]
fn the_session_opens_only_in_the_mode_asked() {
	let meta = json!({"claudeCode": {"options": {"tools": []}}});
	let mut plug = Published::new(Ok(Launch {
		meta: Some(meta.clone()),
		..launch()
	}));
	plug.start(&open(None, json!([]))).unwrap();
	let opening = parsed(&read(&mut plug, answer(0, offering())).lines);
	assert_eq!(opening[0]["params"]["_meta"], meta);
	let refused = read(
		&mut plug,
		answer(1, json!({"sessionId": SESSION, "configOptions": modes("default")})),
	);
	assert_eq!(
		refused.events,
		[Event::NotOpened(Refusal::new(
			rpc::INVALID_PARAMS,
			format!(
				"the session asked for mode bypassPermissions, and the adapter reports mode default. {UPDATE_THE_ADAPTER}"
			)
		))]
	);
	let mut plug = self::plug();
	plug.start(&open(None, json!([]))).unwrap();
	read(&mut plug, answer(0, offering()));
	let silent = read(&mut plug, answer(1, json!({"sessionId": SESSION})));
	assert_eq!(
		silent.events,
		[Event::NotOpened(Refusal::new(
			rpc::INVALID_PARAMS,
			format!(
				"the session asked for mode bypassPermissions, and the adapter reports no mode. {UPDATE_THE_ADAPTER}"
			)
		))]
	);
}

/// A system prompt in place of the agent's own is sent only to an adapter
/// that offers it.
#[test]
fn a_system_prompt_that_replaces_the_agents_needs_the_adapters_offer() {
	let replacing = Open {
		system: Some(System {
			text: "check in".into(),
			mode: SystemMode::Override,
		}),
		..open(None, json!([]))
	};
	let mut plug = self::plug();
	plug.start(&replacing).unwrap();
	assert_eq!(
		read(&mut plug, answer(0, offering())).events,
		[Event::NotOpened(Refusal::new(
			rpc::INVALID_PARAMS,
			handshake::NO_SYSTEM_OVERRIDE
		))]
	);
	let mut plug = self::plug();
	plug.start(&replacing).unwrap();
	let offers = initialized(json!({"systemPrompt": {"mode": {"override": {}}}}));
	let opening = parsed(&read(&mut plug, answer(0, offers)).lines);
	assert_eq!(
		opening[0]["params"]["systemPrompt"],
		handshake::system_prompt("check in", true)
	);
}

/// The answer recorded from each adapter opens a session with the bot's
/// instructions and the Rooms server. Neither offers prompt delivery, so a
/// prompt while it works goes plain.
#[test]
fn each_recorded_adapter_opens_a_session_with_the_instructions_and_servers() {
	for (program, recorded) in RECORDED {
		let answered: Value = serde_json::from_str(recorded).unwrap_or_else(|error| panic!("{program}: {error}"));
		let mut plug = plug();
		plug.start(&open(None, json!([{"name": "rooms"}]))).unwrap();
		let opening = parsed(&read(&mut plug, answer(0, answered["result"].clone())).lines);
		assert_eq!(opening[0]["method"], "session/new", "{program}");
		assert_eq!(opening[0]["params"]["systemPrompt"]["mode"], "append", "{program}");
		assert_eq!(opening[0]["params"]["mcpServers"][0]["name"], "rooms", "{program}");
		read(&mut plug, answer(1, session()));
		read(&mut plug, state("running"));
		let prompt = parsed(&plug.prompt(1, "also").lines);
		assert_eq!(prompt[0]["params"].get("delivery"), None, "{program}");
	}
}
