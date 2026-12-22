//! A harness reached through its Agent Client Protocol adapter. One adapter
//! process holds a conversation's thread across turns: it opens or continues
//! the conversation's session and speaks JSON-RPC on its standard input and
//! output. The bot speaks ACP version 2 with the proposals it adopts, which
//! `docs/rooms/acp-conformance.md` records.
pub(crate) mod answer_delivery;
pub(crate) mod asked;
pub(crate) mod bounds;
mod ceiling;
pub(crate) mod handshake;
pub(crate) mod reported;
pub(crate) mod rpc;
mod run;
mod updates;
mod v2;
pub(crate) mod work_origins;

use super::{Invocation, Thread, Turn};
use run::Setup;
#[cfg(test)]
pub(crate) use run::refusal_kind;
pub(crate) use run::{provider_refusal, status_kind};
use std::{ffi::OsString, path::Path};

/// A run of `program` that holds the conversation's thread, or a check-in's
/// for one turn.
pub(super) fn thread(
	program: OsString,
	args: Vec<OsString>,
	answer_receipts: bool,
	rooms: Option<super::mcp::Server>,
	turn: &Turn<'_>,
) -> Invocation {
	// The id travels as JSON, never on a command line, so the stored id is
	// asked for as the runner kept it.
	let resume = turn.session.clone();
	let setup = Setup {
		rooms,
		environment: Vec::new(),
		// `supports` refused a home that is not UTF-8. The working directory
		// shares the home's parent, under a name the bot makes.
		cwd: turn.workdir.to_string_lossy().into_owned(),
		resume: resume.clone(),
		system: turn.system.to_owned(),
		model: turn.model.map(str::to_owned),
		effort: turn.effort.map(str::to_owned),
		permission: turn.permission,
		answer_receipts,
		check_in: turn.check_in,
	};
	let thread: Box<dyn Thread> = Box::new(v2::Client::new(setup));
	Invocation {
		program,
		args,
		env: Vec::new(),
		prompt: turn.prompt.to_owned(),
		thread,
		prepare: Vec::new(),
		resume: resume.map(|resume| resume.id),
	}
}

/// Why an adapter cannot take `home` as its working directory's parent:
/// ACP carries the working directory as text.
pub fn text_home(home: &Path) -> Result<(), String> {
	match home.to_str() {
		Some(_) => Ok(()),
		None => Err(format!(
			"an ACP adapter takes its working directory as text, and {} is not UTF-8",
			home.display()
		)),
	}
}

#[cfg(test)]
mod tests;
