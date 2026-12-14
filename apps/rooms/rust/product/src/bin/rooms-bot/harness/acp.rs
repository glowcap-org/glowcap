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

use super::{Extensions, FailureKind, Harness, Invocation, Permission, Prepare, Signal, Stdin, Thread, Turn, lines};
use run::Setup;
pub(crate) use run::{provider_refusal, refusal_kind};
use std::{ffi::OsString, path::Path};

/// One adapter: the name `--harness` takes, the program it runs, the plug
/// of the bot's own adapter that relays it, and whether its agent asks
/// before it leaves its working directory.
pub struct Acp {
	rooms: Option<super::mcp::Server>,
	pub(super) name: &'static str,
	program: fn() -> OsString,
	/// The plug `rooms-bot adapter` relays the program through, or none when
	/// the bot's client speaks to the program itself.
	plug: Option<&'static str>,
	/// Whether the agent asks before it reads, writes, or runs anything
	/// outside its working directory, so the bot's answers can hold a `safe`
	/// run there. Claude Code and Codex read outside it without asking.
	confined: bool,
	/// The tool-free harness a scheduled check-in runs beside the adapter's
	/// thread, which also reads the check-in's output, as Pi's prompt mode
	/// is beside its plug. None when the profile runs no check-ins.
	check_in: Option<&'static dyn Harness>,
}

/// The program of the Claude Code adapter the protocol's organization
/// publishes.
pub const CLAUDE_PROGRAM: &str = "claude-agent-acp";

/// The program of the Codex adapter.
pub const CODEX_PROGRAM: &str = "codex-acp";

/// The Claude Code adapter, relayed through the bot's own adapter.
pub const CLAUDE: Acp = Acp {
	rooms: None,
	name: "claude-acp",
	program: || CLAUDE_PROGRAM.into(),
	plug: Some("claude"),
	confined: false,
	check_in: None,
};

/// The Codex adapter, relayed through the bot's own adapter.
pub const CODEX: Acp = Acp {
	rooms: None,
	name: "codex-acp",
	program: || CODEX_PROGRAM.into(),
	plug: Some("codex"),
	confined: false,
	check_in: None,
};

/// The stand-in ACP agent of the bot's process tests, which advertises
/// prompt delivery's `steer`. Its check-ins run the stand-in harness.
#[cfg(any(test, feature = "test-support"))]
pub const FAKE: Acp = Acp {
	rooms: None,
	name: "fake-acp",
	program: || super::fake::companion("rooms-bot-fake-acp"),
	plug: None,
	confined: true,
	check_in: Some(&super::fake::Fake),
};

impl Acp {
	pub(super) fn with_rooms(self, glowcap: &Path) -> Self {
		Self {
			rooms: super::mcp::Server::new(glowcap),
			..self
		}
	}
}

impl Harness for Acp {
	fn scheduled(&self) -> Option<&dyn super::ScheduledHarness> {
		self.check_in.and_then(|check_in| check_in.scheduled())
	}

	fn name(&self) -> &'static str {
		self.name
	}

	fn program(&self) -> OsString {
		(self.program)()
	}

	/// The bot answers an adapter's permission requests by the run's ceiling,
	/// so a `safe` run needs an agent that asks before it leaves its working
	/// directory. ACP carries the working directory as text, so a home that
	/// is not UTF-8 is refused.
	fn supports(&self, permission: Permission, home: &Path) -> Result<(), String> {
		text_home(home)?;
		match permission {
			Permission::Safe if !self.confined => Err(unconfined(self.name)),
			Permission::Full | Permission::Safe => Ok(()),
		}
	}

	/// An adapter runs its agent with whatever the agent's home installs, and
	/// ACP gives the bot no way to turn that off.
	fn loads(&self, extensions: Extensions) -> Result<(), String> {
		match extensions {
			Extensions::Installed => Ok(()),
			Extensions::None => Err(LOADS_INSTALLED.into()),
		}
	}

	fn invocation(&self, turn: &Turn<'_>) -> Invocation {
		match self.plug {
			Some(plug) => own(plug, turn, self.rooms.clone()),
			None => thread(self.program(), Vec::new(), false, self.rooms.clone(), turn),
		}
	}

	fn text_is_delta(&self) -> bool {
		true
	}

	/// The adapter's thread reads every line the process writes, so a line
	/// read apart from it is a check-in's.
	fn read(&self, line: &str) -> Vec<Signal> {
		self.check_in.map_or_else(Vec::new, |check_in| check_in.read(line))
	}

	/// An adapter reports failures in its answers, so an exit is classified
	/// only by its status.
	fn exit(&self, code: Option<i32>, stderr_tail: &str) -> Option<(FailureKind, String)> {
		(code != Some(0)).then(|| (FailureKind::Crash, lines::exit_detail(code, stderr_tail)))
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

/// Why a run that loads nothing installed is refused: an ACP adapter runs
/// its agent with whatever the agent's home installs.
pub(crate) const LOADS_INSTALLED: &str = "an ACP adapter loads what its agent's home installs, and the bot cannot \
	turn that off. Use --extensions installed";

/// A run of the bot's own adapter, `rooms-bot adapter <plug>`, which runs
/// its harness through the plug named and advertises prompt delivery. The
/// harness keeps its sessions in the conversation's state directory, and
/// the adapter holds it to the run's permission and extensions. The session
/// opens with `rooms` among its MCP servers, for a plug that relays them.
pub fn own(plug: &str, turn: &Turn<'_>, rooms: Option<super::mcp::Server>) -> Invocation {
	let program = std::env::current_exe().map_or_else(|_| "rooms-bot".into(), OsString::from);
	let sessions = turn.state.to_path_buf();
	let mut args: Vec<OsString> = ["adapter", plug, "--sessions"].map(OsString::from).into();
	args.push(sessions.clone().into());
	args.extend(
		[
			"--extensions",
			turn.extensions.as_str(),
			"--permission",
			turn.permission.as_str(),
		]
		.map(OsString::from),
	);
	let mut invocation = thread(program, args, true, rooms, turn);
	invocation.prepare.push(Prepare::Dir(sessions));
	invocation
}

/// A run of `program` that holds the conversation's thread.
fn thread(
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
