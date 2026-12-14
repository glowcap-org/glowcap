//! A process-local Rooms server. The server reads the live turn file from
//! its environment on every call. No route or credential enters a command
//! line, the agent's project, or its installed configuration.
use super::{Invocation, Stdin};
use crate::bot::act;
use serde_json::{Value, json};
use std::{ffi::OsString, path::Path};

impl Invocation {
	/// Run the process with the turn's environment, and let its thread repeat
	/// that environment to the servers it registers.
	pub fn carry_turn(&mut self, environment: Vec<(OsString, OsString)>) {
		if let Stdin::Thread { thread, .. } = &mut self.stdin {
			thread.carry_environment(&environment);
		}
		self.env.extend(environment);
	}
}

/// What a call needs beside its wait and its verb's budget: admission before
/// the budget starts, the second read of the turn file, and the write of its
/// result. The verb's closing look runs inside its budget.
const RECEIPT_RESERVE_SECONDS: u64 = 20;
/// The longest a queued call may wait for the server to reach it. A call that
/// starts after this could outlast the client's tool timeout, so the server
/// refuses it without acting.
pub const CALL_WAIT_LIMIT: std::time::Duration = std::time::Duration::from_secs(20);
/// The tool timeout Codex and Pi get. A call that waited the whole
/// [`CALL_WAIT_LIMIT`] and then spent its whole verb budget still has the
/// receipt reserve left.
const TIMEOUT_SECONDS: u64 = act::VERB_BUDGET_MS / 1_000 + CALL_WAIT_LIMIT.as_secs() + RECEIPT_RESERVE_SECONDS;
const NAME: &str = "glowcap_rooms";
const ARGS: [&str; 4] = ["apps", "rooms", "bot", "mcp"];
/// The Pi extension that registers the server and trims a stale tool list.
const PI_EXTENSION: &str = include_str!("mcp/pi.js");
/// The variable that carries the server's registration to that extension.
const PI_REGISTRATION: &str = "GLOWCAP_ROOMS_MCP";

#[derive(Clone)]
pub(crate) struct Server(String);

impl Server {
	pub fn new(glowcap: &Path) -> Option<Self> {
		if !glowcap.is_absolute() {
			return None;
		}
		Some(Self(glowcap.to_str()?.to_owned()))
	}

	/// ACP's stdio registration. It has no timeout field, so an ACP agent
	/// applies its own tool timeout and the wait bound cannot follow it.
	/// An adapter may start the server without its
	/// own environment, so the turn's variables travel in the registration.
	/// ACP carries text, so a value that is not UTF-8 refuses with its name.
	pub fn acp(&self, environment: &[(OsString, OsString)]) -> Result<Value, &'static str> {
		let mut env = Vec::new();
		for name in act::TURN_ENVIRONMENT {
			if let Some((_, value)) = environment.iter().find(|(key, _)| key == name) {
				env.push(json!({"name": name, "value": value.to_str().ok_or(name)?}));
			}
		}
		Ok(json!({"type":"stdio", "name": NAME, "command": self.0, "args": ARGS, "env": env}))
	}

	/// Codex forwards an allowlist of environment names to stdio servers.
	/// The entry is a `-c` override for this one invocation, so it never
	/// enters a Codex configuration file.
	pub fn codex(&self) -> String {
		let env = act::TURN_ENVIRONMENT;
		let command = super::codex::toml_string(&self.0);
		format!(
			"mcp_servers.{NAME}={{command={command},args={},env_vars={},tool_timeout_sec={TIMEOUT_SECONDS}}}",
			json!(ARGS),
			json!(env)
		)
	}

	/// Pi loads explicit extensions even with discovery off. The extension is
	/// one committed file. Its registration travels in the environment, so
	/// no value is spliced into the script. In an isolated run the extension
	/// uses the SDK's empty configuration, so no installed servers connect.
	pub fn pi(&self, extensions: super::Extensions) -> (&'static str, (OsString, OsString)) {
		let registration = json!({
			"name": NAME,
			"command": self.0,
			"args": ARGS,
			"timeout": TIMEOUT_SECONDS,
			"isolated": extensions == super::Extensions::None,
		});
		(PI_EXTENSION, (PI_REGISTRATION.into(), registration.to_string().into()))
	}
}
