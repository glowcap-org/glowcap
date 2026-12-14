//! A harness run through the bot's own adapter, `rooms-bot adapter <plug>`,
//! one constructor for every plug. The adapter runs the agent the plug
//! names and holds it to the run's permission and extensions, so the client
//! knows no agent's particulars: it speaks the adapter's ACP, gives the
//! session the Rooms server when the adapter offers stdio servers and the
//! run is full, and asks each plug what it can hold. The harness keeps its
//! sessions in the conversation's state directory.
use super::{Extensions, Harness, Invocation, Permission, Prepare, Turn, acp, mcp};
use crate::bot::adapter::{Options, PlugName};
use std::{
	ffi::OsString,
	path::{Path, PathBuf},
};

pub struct Own {
	plug: PlugName,
	/// The executable whose bot actions a safe run may run, and which serves
	/// the Rooms tools.
	glowcap: PathBuf,
	rooms: Option<mcp::Server>,
}

impl Own {
	pub fn new(plug: PlugName, glowcap: &Path) -> Self {
		Self {
			plug,
			glowcap: glowcap.to_owned(),
			rooms: mcp::Server::new(glowcap),
		}
	}
}

impl Harness for Own {
	fn checks_in(&self) -> bool {
		self.plug.checks_in()
	}

	fn name(&self) -> &'static str {
		self.plug.name()
	}

	/// The program the plug starts, which the bot finds on `PATH` before it
	/// serves.
	fn program(&self) -> OsString {
		self.plug.program().into()
	}

	fn supports(&self, permission: Permission, extensions: Extensions, home: &Path) -> Result<(), String> {
		self.plug.supports(permission, extensions, home, &self.glowcap)
	}

	fn invocation(&self, turn: &Turn<'_>) -> Invocation {
		let program = std::env::current_exe().map_or_else(|_| "rooms-bot".into(), OsString::from);
		let sessions = turn.state.to_path_buf();
		let options = Options {
			permission: turn.permission,
			extensions: turn.extensions,
			sessions: Some(sessions.clone()),
			home: Some(turn.home.to_owned()),
			glowcap: Some(self.glowcap.clone()),
			inbox: turn.inbox.map(Path::to_owned),
			check_in: turn.check_in,
		};
		let mut args: Vec<OsString> = ["adapter", self.plug.name()].map(OsString::from).into();
		args.extend(options.args());
		let mut invocation = acp::thread(program, args, true, self.rooms.clone(), turn);
		invocation.prepare.push(Prepare::Dir(sessions));
		invocation
	}

	fn text_is_delta(&self) -> bool {
		true
	}
}

#[cfg(test)]
mod tests;
