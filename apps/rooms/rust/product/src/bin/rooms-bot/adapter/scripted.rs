//! The scripted plug, which stands in for a harness in the bot's tests. It
//! runs `rooms-bot-scripted-agent`, built beside the bot, through the relay
//! of a published adapter, as the Claude Code and Codex plugs run theirs.
//! The agent obeys directives a test writes in its lines and loads nothing,
//! so the plug holds a run of either permission with either extensions
//! value. Its session's `mode` is the run's permission, and a check-in is
//! confined and given no servers, as a check-in of Claude Code is.
use super::{
	Options,
	published::{Launch, UPDATE_THE_ADAPTER},
};
use std::ffi::OsString;

/// The name the scripted agent is built under.
const AGENT: &str = "rooms-bot-scripted-agent";

/// The scripted agent's program, built beside this executable.
pub fn program() -> OsString {
	std::env::current_exe()
		.ok()
		.and_then(|exe| exe.parent().map(|dir| dir.join(AGENT)))
		.map_or_else(|| AGENT.into(), Into::into)
}

/// How the relay runs the scripted agent for a run with `options`.
pub fn launch(options: &Options) -> Launch {
	Launch {
		program: program(),
		env: Vec::new(),
		prepare: Vec::new(),
		mode: options.permission.as_str(),
		withheld: UPDATE_THE_ADAPTER,
		meta: None,
		servers: !options.check_in,
		forms: None,
		failures: None,
		confined: options.check_in,
	}
}
