//! A process-local Rooms server. The server reads the live turn file from
//! its environment on every call. No route or credential enters a command
//! line, the agent's project, or its installed configuration.
use super::{Invocation, Stdin};
use crate::bot::act;
use serde_json::{Value, json};
use std::{ffi::OsString, path::Path, time::Duration};

impl Invocation {
	/// Run the process with the turn's environment, and let its thread repeat
	/// that environment to the servers it registers.
	pub fn carry_turn(&mut self, environment: Vec<(OsString, OsString)>) {
		match &mut self.stdin {
			Stdin::Thread { thread, .. } => thread.carry_environment(&environment),
			#[cfg(any(test, feature = "test-support"))]
			Stdin::Prompt(_) => {}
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
pub const CALL_WAIT_LIMIT: Duration = Duration::from_secs(20);
/// The tool timeout Pi's extension gives the server, which ACP's stdio
/// registration has no field for. A call that waited the whole
/// [`CALL_WAIT_LIMIT`] and then spent its whole verb budget still has the
/// receipt reserve left.
pub(crate) const TIMEOUT_SECONDS: u64 =
	act::VERB_BUDGET_MS / 1_000 + CALL_WAIT_LIMIT.as_secs() + RECEIPT_RESERVE_SECONDS;
const NAME: &str = "glowcap_rooms";
const ARGS: [&str; 4] = ["apps", "rooms", "bot", "mcp"];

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
}
