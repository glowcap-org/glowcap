//! How the Pi plug starts `pi --mode rpc` for one session: where Pi keeps
//! it, the session's instructions, what the run loads, and the one MCP
//! server the session may be given.
//!
//! Pi has no MCP client of its own, so the plug writes an extension beside
//! the conversation's sessions and hands it the server's registration in
//! the environment, so no value is spliced into the script. Pi loads an
//! explicit extension even when the run loads nothing installed, and then
//! the extension connects no installed server either.
//!
//! A check-in runs with no session, no tools, nothing installed, and its
//! own system prompt in place of Pi's, so it refuses a session to continue
//! and any MCP server.
use super::{NOTHING_INSTALLED, OPENING, command};
use crate::bot::{
	adapter::{
		Options,
		plug::{NO_SERVERS, Open, Start, SystemMode},
	},
	harness::{
		Extensions, Prepare,
		acp::rpc::{self, Refusal},
		lines::{resumable, str_at},
	},
};
use serde_json::{Value, json};
use std::ffi::OsString;

/// The program the plug starts, found on `PATH`.
pub const PROGRAM: &str = "pi";

/// The extension that registers the session's MCP server and trims a stale
/// tool list, and the file in the sessions directory that holds it.
const EXTENSION: &str = include_str!("rooms-mcp.js");
const EXTENSION_FILE: &str = "rooms-mcp.js";

/// The variable that carries the server's registration to the extension.
const REGISTRATION: &str = "GLOWCAP_ROOMS_MCP";

/// What a check-in turns off beside what it does not load.
const CHECK_IN: [&str; 6] = [
	"--no-session",
	"--no-tools",
	"--exclude-tools",
	"*",
	"--no-themes",
	"--no-context-files",
];

/// Why a check-in cannot continue a session.
pub(super) const FRESH_CHECK_IN: &str = "a check-in opens a fresh session and continues none";

/// How to start Pi for `open` under `options`, or why it cannot be.
pub(super) fn start(options: &Options, open: &Open) -> Result<Start, Refusal> {
	let invalid = |detail: &str| Refusal::new(rpc::INVALID_PARAMS, detail);
	super::Pi::supports(options.permission).map_err(invalid)?;
	let mut args: Vec<OsString> = ["--mode", "rpc"].map(OsString::from).into();
	let (mut env, mut prepare) = (Vec::new(), Vec::new());
	if options.check_in {
		if open.resume.is_some() {
			return Err(invalid(FRESH_CHECK_IN));
		}
		if open.servers.as_array().is_some_and(|servers| !servers.is_empty()) {
			return Err(invalid(NO_SERVERS));
		}
		args.extend(CHECK_IN.map(OsString::from));
	} else {
		let sessions = options
			.sessions
			.as_ref()
			.ok_or_else(|| invalid("Pi keeps its sessions in --sessions"))?;
		args.extend(["--session-dir".into(), sessions.into()]);
		if let Some(asked) = &open.resume {
			let session = resumable(Some(asked)).ok_or_else(|| {
				let detail = format!("Pi names its sessions by UUID, and {asked} is not one");
				Refusal::new(rpc::RESOURCE_NOT_FOUND, detail)
			})?;
			args.extend(["--session".into(), session.into()]);
		}
	}
	if let Some(system) = &open.system {
		let flag = match system.mode {
			SystemMode::Append => "--append-system-prompt",
			SystemMode::Override => "--system-prompt",
		};
		args.extend([flag.into(), system.text.clone().into()]);
	}
	if options.check_in || options.extensions == Extensions::None {
		args.extend(NOTHING_INSTALLED.map(OsString::from));
	}
	if let Some(server) = server(&open.servers, options.extensions).map_err(|detail| invalid(&detail))? {
		let sessions = options
			.sessions
			.as_ref()
			.ok_or_else(|| invalid("Pi keeps its extension in --sessions"))?;
		let file = sessions.join(EXTENSION_FILE);
		prepare.push(Prepare::File {
			at: file.clone(),
			contents: EXTENSION.into(),
		});
		args.extend(["--extension".into(), file.into()]);
		env.push((REGISTRATION.into(), server.registration.to_string().into()));
		env.extend(server.env);
	}
	Ok(Start {
		program: PROGRAM.into(),
		args,
		cwd: open.cwd.clone(),
		env,
		prepare,
		lines: OPENING.iter().map(|(id, name)| command(id, name)).collect(),
	})
}

/// The one server a session's `mcpServers` gives Pi: its registration for
/// the extension, and the variables ACP asks it to run with.
struct Server {
	registration: Value,
	env: Vec<(OsString, OsString)>,
}

/// The server `servers` names, none when it names none, or why Pi cannot
/// take it. The extension isolates the server from what Pi's home installs
/// when the run loads nothing installed.
fn server(servers: &Value, extensions: Extensions) -> Result<Option<Server>, String> {
	let servers = servers.as_array().ok_or("a session's mcpServers is a list")?;
	let [server] = servers.as_slice() else {
		return match servers.len() {
			0 => Ok(None),
			_ => Err("the Pi plug starts one MCP server".into()),
		};
	};
	let text = |pointer: &str| str_at(server, pointer).ok_or_else(|| format!("an MCP server needs {pointer}"));
	if str_at(server, "/type").is_some_and(|kind| kind != "stdio") {
		return Err("the Pi plug starts MCP servers over stdio".into());
	}
	let (name, command) = (text("/name")?, text("/command")?);
	let args = server.get("args").cloned().unwrap_or_else(|| json!([]));
	if !args.as_array().is_some_and(|args| args.iter().all(Value::is_string)) {
		return Err("an MCP server's args are text".into());
	}
	let mut env = Vec::new();
	for variable in server.get("env").and_then(Value::as_array).into_iter().flatten() {
		let (Some(name), Some(value)) = (str_at(variable, "/name"), str_at(variable, "/value")) else {
			return Err("an MCP server's env names each variable and its value".into());
		};
		env.push((name.into(), value.into()));
	}
	let registration = json!({
		"name": name,
		"command": command,
		"args": args,
		"timeout": crate::bot::harness::MCP_TIMEOUT_SECONDS,
		"isolated": extensions == Extensions::None,
	});
	Ok(Some(Server { registration, env }))
}
