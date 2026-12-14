//! The bot's own ACP adapter, run as `rooms-bot adapter <plug>`. It speaks
//! the one ACP profile the bot speaks on its standard input and output, and
//! runs one harness through the plug named: `pi` runs Pi. The bot starts
//! one for each conversation's thread, and any client of the profile can
//! start one too.
//!
//! Options set what the run may do: `--permission full` or `safe` (the
//! default), `--extensions installed` or `none` (the default), and
//! `--sessions <dir>`, where the harness keeps the conversation's
//! sessions, which `pi` needs. A plug refuses a permission its harness
//! cannot hold when the session opens.
mod agent;
mod io;
pub mod pi;
mod plug;
#[cfg(test)]
pub mod replay;

use super::{
	Error,
	harness::{Extensions, Permission},
};
use std::path::PathBuf;

/// Run the adapter `args` names until its client closes its input.
pub async fn run(args: &[String]) -> Result<(), Error> {
	let [plug, options @ ..] = args else {
		return Err(Error::Usage("adapter names its plug: pi".into()));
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
		other => Err(Error::Usage(format!("adapter has no plug named {other:?}"))),
	}
}
