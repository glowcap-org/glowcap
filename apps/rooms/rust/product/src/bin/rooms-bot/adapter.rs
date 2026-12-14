//! The bot's own ACP adapter, run as `rooms-bot adapter <plug>`. It speaks
//! the one ACP profile the bot speaks on its standard input and output, and
//! runs one harness through the plug named. `pi` runs Pi through the Pi
//! plug. `claude` runs Claude Code's published adapter, `claude-agent-acp`,
//! and `codex` runs Codex's, `codex-acp`, each through the ACP plug, which
//! speaks a published adapter's ACP. The bot starts one for each
//! conversation's thread, and any client of the profile can start one too.
//!
//! Options set what the run may do: `--permission full` or `safe` (the
//! default), `--extensions installed` or `none` (the default), and
//! `--sessions <dir>`, where the harness keeps the conversation's
//! sessions, which `pi` needs. A plug refuses a permission its harness
//! cannot hold when the session opens, and so does the ACP plug for a run
//! that loads nothing installed.
mod agent;
mod io;
pub mod pi;
mod plug;
mod published;
#[cfg(test)]
pub mod replay;

use super::{
	Error,
	harness::{Extensions, Permission, acp},
};
use std::path::PathBuf;

/// Run the adapter `args` names until its client closes its input.
pub async fn run(args: &[String]) -> Result<(), Error> {
	let [plug, options @ ..] = args else {
		return Err(Error::Usage("adapter names its plug: pi, claude, or codex".into()));
	};
	let mut permission = Permission::Safe;
	let mut extensions = Extensions::None;
	let mut sessions = None;
	let mut rooms_mcp = false;
	let mut options = options.iter();
	while let Some(option) = options.next() {
		if option == "--rooms-mcp" {
			rooms_mcp = true;
			continue;
		}
		let value = options
			.next()
			.ok_or_else(|| Error::Usage(format!("adapter option {option} takes a value")))?;
		let invalid = || Error::Usage(format!("adapter option {option} takes no value {value:?}"));
		match option.as_str() {
			"--permission" => permission = Permission::parse(value).ok_or_else(invalid)?,
			"--extensions" => extensions = Extensions::parse(value).ok_or_else(invalid)?,
			"--sessions" => sessions = Some(PathBuf::from(value)),
			_ => return Err(Error::Usage(format!("unknown adapter option {option}"))),
		}
	}
	match plug.as_str() {
		"pi" => {
			let sessions = sessions.ok_or_else(|| Error::Usage("adapter pi needs --sessions".into()))?;
			let home = std::env::var_os("HOME").map(PathBuf::from);
			let mut plug = pi::Pi::new(sessions, home, extensions, permission);
			plug.rooms_mcp = rooms_mcp;
			io::serve(agent::Agent::new("pi", plug)).await
		}
		"claude" => {
			let plug = published::Published::new(acp::CLAUDE_PROGRAM, permission, extensions);
			io::serve(agent::Agent::new("claude", plug)).await
		}
		"codex" => {
			let plug = published::Published::new(acp::CODEX_PROGRAM, permission, extensions);
			io::serve(agent::Agent::new("codex", plug)).await
		}
		other => Err(Error::Usage(format!("adapter has no plug named {other:?}"))),
	}
}
