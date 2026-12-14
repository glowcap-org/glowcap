//! A harness reached through its Agent Client Protocol adapter. One adapter
//! process holds a conversation's thread across turns: it opens or continues
//! the conversation's session and speaks JSON-RPC on its standard input and
//! output. The bot speaks ACP version 2 with the proposals it adopts, which
//! `docs/rooms/acp-conformance.md` records.
pub(crate) mod answer_delivery;
mod asked;
pub(crate) mod bounds;
mod ceiling;
pub(crate) mod handshake;
pub(crate) mod reported;
pub(crate) mod rpc;
mod run;
mod updates;
mod v2;
pub(crate) mod work_origins;

use super::{Invocation, Stdin, Thread, Turn};
use run::Setup;
pub(crate) use run::provider_refusal;
#[cfg(test)]
pub(crate) use run::refusal_kind;
use std::{ffi::OsString, path::Path};

/// The stand-in ACP agent of the bot's process tests, which the bot's
/// client speaks to directly. It advertises prompt delivery's `steer` and a
/// system prompt that replaces its own, so its check-ins run as a thread for
/// one turn.
#[cfg(any(test, feature = "test-support"))]
pub struct FakeAcp;

#[cfg(any(test, feature = "test-support"))]
impl super::Harness for FakeAcp {
	fn checks_in(&self) -> bool {
		true
	}

	fn name(&self) -> &'static str {
		"fake-acp"
	}

	fn program(&self) -> OsString {
		super::fake::companion("rooms-bot-fake-acp")
	}

	/// ACP carries the working directory as text, so a home that is not
	/// UTF-8 is refused, and the stand-in loads what its home installs.
	fn supports(
		&self,
		_permission: super::Permission,
		extensions: super::Extensions,
		home: &Path,
	) -> Result<(), String> {
		text_home(home)?;
		match extensions {
			super::Extensions::Installed => Ok(()),
			super::Extensions::None => Err(LOADS_INSTALLED.into()),
		}
	}

	fn invocation(&self, turn: &Turn<'_>) -> Invocation {
		thread(self.program(), Vec::new(), false, None, turn)
	}

	fn text_is_delta(&self) -> bool {
		true
	}
}

/// Why a `safe` run of the agent behind `name` is refused: it reads outside
/// its working directory without asking.
pub(crate) fn unconfined(name: &str) -> String {
	format!(
		"the agent behind {name} reads outside its working directory without asking, so the bot cannot hold it \
		 there. Use --permission full, in a container or as a separate user if the machine matters"
	)
}

/// Why the stand-in refuses a run that loads nothing installed: an ACP
/// adapter runs its agent with whatever the agent's home installs.
#[cfg(any(test, feature = "test-support"))]
const LOADS_INSTALLED: &str = "an ACP adapter loads what its agent's home installs, and the bot cannot \
	turn that off. Use --extensions installed";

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
	let resume = turn.session.map(str::to_owned);
	let setup = Setup {
		rooms,
		environment: Vec::new(),
		// `supports` refused a home that is not UTF-8. The working directory
		// shares the home's parent, under a name the bot makes.
		cwd: turn.workdir.to_string_lossy().into_owned(),
		resume: resume.clone(),
		system: turn.system.to_owned(),
		model: turn.model.map(str::to_owned),
		permission: turn.permission,
		answer_receipts,
		check_in: turn.check_in,
	};
	let thread: Box<dyn Thread> = Box::new(v2::Client::new(setup));
	Invocation {
		program,
		args,
		env: Vec::new(),
		stdin: Stdin::Thread {
			prompt: turn.prompt.to_owned(),
			thread,
		},
		prepare: Vec::new(),
		resume,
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
