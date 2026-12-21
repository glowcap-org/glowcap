//! A harness run through the bot's own adapter, `rooms-bot adapter <plug>`,
//! one constructor for every plug. The adapter runs the agent the plug
//! names and holds it to the run's permission and extensions, so the client
//! knows no agent's particulars: it speaks the adapter's ACP, gives the
//! session the Rooms server when the adapter offers stdio servers and the
//! run is full, and asks each plug what it can hold. The harness keeps its
//! sessions in the conversation's state directory.
use super::{Extensions, FailureKind, Invocation, Permission, Prepare, Turn, acp, lines, mcp};
use crate::bot::{
	ERROR_LINE_PREFIX,
	adapter::{Options, PlugName},
};
use std::{
	ffi::OsString,
	path::{Path, PathBuf},
};

/// One coding agent's adapter: the plug `--harness` names.
pub struct Own {
	plug: PlugName,
	/// The executable whose bot actions a safe run may run, and which serves
	/// the Rooms tools.
	glowcap: PathBuf,
	rooms: Option<mcp::Server>,
	/// What a unit test runs in the adapter's place, built for each turn.
	#[cfg(test)]
	pub script: Option<Script>,
}

/// A unit test's own process for a turn.
#[cfg(test)]
pub type Script = Box<dyn Fn(&Turn<'_>) -> Invocation>;

impl Own {
	pub fn new(plug: PlugName, glowcap: &Path) -> Self {
		Self {
			plug,
			glowcap: glowcap.to_owned(),
			rooms: mcp::Server::new(glowcap),
			#[cfg(test)]
			script: None,
		}
	}

	/// Whether a scheduled check-in can run: a fresh, unsaved session with
	/// no tools, which the adapter enforces apart from the prompt.
	pub fn checks_in(&self) -> bool {
		self.plug.checks_in()
	}

	/// The name `--harness` takes.
	pub fn name(&self) -> &'static str {
		self.plug.name()
	}

	/// The program the plug starts, which the bot finds before it serves: a
	/// bare name found on `PATH`, or a path.
	pub fn program(&self) -> Option<OsString> {
		self.plug.program()
	}

	/// Refuse a permission or a choice of extensions the plug cannot hold,
	/// with the reason an operator needs. `serve` asks before any turn runs,
	/// so an agent never runs with less confinement than was requested.
	/// `home` is the bot's home, which a safe run may write as well as its
	/// working directory.
	pub fn supports(&self, permission: Permission, extensions: Extensions, home: &Path) -> Result<(), String> {
		self.plug.supports(permission, extensions, home, &self.glowcap)
	}

	/// The process a turn runs: the bot's own adapter with the plug and the
	/// run's options.
	pub fn invocation(&self, turn: &Turn<'_>) -> Invocation {
		#[cfg(test)]
		if let Some(script) = &self.script {
			return script(turn);
		}
		let program = std::env::current_exe().map_or_else(|_| "rooms-bot".into(), OsString::from);
		let sessions = turn.state.to_path_buf();
		let options = Options {
			permission: turn.permission,
			extensions: turn.extensions,
			sessions: Some(sessions.clone()),
			home: Some(turn.home.to_owned()),
			glowcap: Some(self.glowcap.clone()),
			inbox: turn.inbox.cloned(),
			check_in: turn.check_in,
		};
		let mut args: Vec<OsString> = ["adapter", self.plug.name()].map(OsString::from).into();
		args.extend(options.args());
		let mut invocation = acp::thread(program, args, true, self.rooms.clone(), turn);
		invocation.prepare.push(Prepare::Dir(sessions));
		invocation
	}
}

/// The failure the adapter's exit reports from its status and the end of its
/// standard error, or none when the exit was clean. The adapter fails with
/// the reason its agent ended as the last line it writes on standard error,
/// so a failed status reads that line. Any other failure reads as an
/// agent's.
pub fn adapter_exit(code: Option<i32>, stderr_tail: &str) -> Option<(FailureKind, String)> {
	let detail = match code {
		Some(0) => return None,
		Some(_) => adapter_reason(stderr_tail).map_or_else(|| lines::exit_detail(code, stderr_tail), str::to_owned),
		None => lines::exit_detail(code, stderr_tail),
	};
	Some((FailureKind::Crash, detail))
}

/// The reason the adapter gave for failing, from the last line of `tail`
/// when that line is the adapter's own.
fn adapter_reason(tail: &str) -> Option<&str> {
	let last = tail.lines().map(str::trim).rfind(|line| !line.is_empty())?;
	last.strip_prefix(ERROR_LINE_PREFIX.trim_end())
		.map(str::trim)
		.filter(|reason| !reason.is_empty())
}

#[cfg(test)]
mod tests;
