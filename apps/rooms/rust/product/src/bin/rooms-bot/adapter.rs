//! The bot's own ACP adapter, run as `rooms-bot adapter <plug>`. It speaks
//! the one ACP profile the bot speaks on its standard input and output, and
//! runs one harness through the plug named. `pi` runs Pi through the Pi
//! plug. `claude` runs Claude Code's published adapter and `codex` runs
//! Codex's, each through the relay of a published adapter with the value
//! its own module builds. The bot starts one for each conversation's
//! thread and for each scheduled check-in, and any client of the profile
//! can start one too.
//!
//! [`Options`] set what the run may do. A plug refuses a run its harness
//! cannot hold when the session opens, and [`PlugName::supports`] says the same
//! before the bot serves its first turn.
mod agent;
mod claude;
mod codex;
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
use std::{
	ffi::OsString,
	path::{Path, PathBuf},
};

/// The plugs the adapter runs, by the name `rooms-bot adapter` and
/// `--harness` take.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PlugName {
	Claude,
	Codex,
	Pi,
}

impl PlugName {
	pub const ALL: [PlugName; 3] = [PlugName::Claude, PlugName::Codex, PlugName::Pi];

	pub fn parse(name: &str) -> Option<Self> {
		Self::ALL.into_iter().find(|plug| plug.name() == name)
	}

	pub fn name(self) -> &'static str {
		match self {
			PlugName::Claude => "claude",
			PlugName::Codex => "codex",
			PlugName::Pi => "pi",
		}
	}

	/// The program the plug starts, found on `PATH`.
	pub fn program(self) -> &'static str {
		match self {
			PlugName::Claude => claude::PROGRAM,
			PlugName::Codex => codex::PROGRAM,
			PlugName::Pi => pi::PROGRAM,
		}
	}

	/// Why the plug cannot hold a run with `permission` and `extensions`, for
	/// a bot whose home is `home` and whose actions run `glowcap`. The plug
	/// refuses the same run when its session opens.
	pub fn supports(
		self,
		permission: Permission,
		extensions: Extensions,
		home: &Path,
		glowcap: &Path,
	) -> Result<(), String> {
		acp::text_home(home)?;
		match self {
			PlugName::Claude => claude::supports(permission, extensions, home, glowcap),
			PlugName::Codex => codex::supports(permission, extensions).map(drop),
			PlugName::Pi => pi::Pi::supports(permission).map_err(str::to_owned),
		}
	}

	/// Whether the plug opens a scheduled check-in: a fresh, unsaved
	/// session with no tools, whose system prompt replaces the agent's own.
	pub fn checks_in(self) -> bool {
		match self {
			PlugName::Claude | PlugName::Pi => true,
			PlugName::Codex => false,
		}
	}
}

/// What one adapter run may do, from its command line.
#[derive(Clone, Debug, PartialEq)]
pub struct Options {
	/// `--permission full` or `safe`, the default.
	pub permission: Permission,
	/// `--extensions installed` or `none`, the default.
	pub extensions: Extensions,
	/// `--sessions <dir>`: where the harness keeps the conversation's
	/// sessions and the plug its private files.
	pub sessions: Option<PathBuf>,
	/// `--home <dir>`: the bot's home, which a safe run may write.
	pub home: Option<PathBuf>,
	/// `--glowcap <path>`: the executable whose bot actions a safe run may
	/// run.
	pub glowcap: Option<PathBuf>,
	/// `--inbox <dir>`: the files the turn's messages attach, which a safe
	/// run may read.
	pub inbox: Option<PathBuf>,
	/// `--check-in`: the session is a scheduled check-in.
	pub check_in: bool,
}

impl Default for Options {
	fn default() -> Self {
		Self {
			permission: Permission::Safe,
			extensions: Extensions::None,
			sessions: None,
			home: None,
			glowcap: None,
			inbox: None,
			check_in: false,
		}
	}
}

impl Options {
	/// The options `args` name, or why they name none.
	pub fn parse(args: &[String]) -> Result<Self, String> {
		let mut options = Self::default();
		let mut args = args.iter();
		while let Some(option) = args.next() {
			if option == "--check-in" {
				options.check_in = true;
				continue;
			}
			let value = args
				.next()
				.ok_or_else(|| format!("adapter option {option} takes a value"))?;
			let invalid = || format!("adapter option {option} takes no value {value:?}");
			match option.as_str() {
				"--permission" => options.permission = Permission::parse(value).ok_or_else(invalid)?,
				"--extensions" => options.extensions = Extensions::parse(value).ok_or_else(invalid)?,
				"--sessions" => options.sessions = Some(value.into()),
				"--home" => options.home = Some(value.into()),
				"--glowcap" => options.glowcap = Some(value.into()),
				"--inbox" => options.inbox = Some(value.into()),
				_ => return Err(format!("unknown adapter option {option}")),
			}
		}
		Ok(options)
	}

	/// The command line that [`Options::parse`] reads back as these options.
	pub fn args(&self) -> Vec<OsString> {
		let mut args: Vec<OsString> = [
			"--permission",
			self.permission.as_str(),
			"--extensions",
			self.extensions.as_str(),
		]
		.map(OsString::from)
		.into();
		for (option, path) in [
			("--sessions", &self.sessions),
			("--home", &self.home),
			("--glowcap", &self.glowcap),
			("--inbox", &self.inbox),
		] {
			if let Some(path) = path {
				args.extend([option.into(), path.into()]);
			}
		}
		if self.check_in {
			args.push("--check-in".into());
		}
		args
	}
}

/// Run the adapter `args` names until its client closes its input.
pub async fn run(args: &[String]) -> Result<(), Error> {
	let [name, options @ ..] = args else {
		let names: Vec<&str> = PlugName::ALL.map(PlugName::name).into();
		return Err(Error::Usage(format!("adapter names its plug: {}", names.join(", "))));
	};
	let plug = PlugName::parse(name).ok_or_else(|| Error::Usage(format!("adapter has no plug named {name:?}")))?;
	let options = Options::parse(options).map_err(Error::Usage)?;
	match plug {
		PlugName::Pi => {
			let user_home = std::env::var_os("HOME").map(PathBuf::from);
			io::serve(agent::Agent::new(plug.name(), pi::Pi::new(options, user_home))).await
		}
		PlugName::Claude => {
			let relay = published::Published::new(claude::launch(&options));
			io::serve(agent::Agent::new(plug.name(), relay)).await
		}
		PlugName::Codex => {
			let relay = published::Published::new(codex::launch(&options, codex::sign_in()));
			io::serve(agent::Agent::new(plug.name(), relay)).await
		}
	}
}

#[cfg(test)]
#[test]
fn options_read_back_from_their_command_line() {
	let options = Options {
		permission: Permission::Full,
		extensions: Extensions::Installed,
		sessions: Some("/w/bot/harness/c1".into()),
		home: Some("/w/bot/home".into()),
		glowcap: Some("/opt/glowcap".into()),
		inbox: Some("/w/bot/inbox/c1".into()),
		check_in: true,
	};
	let args: Vec<String> = options
		.args()
		.iter()
		.map(|arg| arg.to_string_lossy().into_owned())
		.collect();
	assert_eq!(Options::parse(&args), Ok(options));
	assert_eq!(Options::parse(&[]), Ok(Options::default()));
	assert!(Options::parse(&["--permission".into()]).is_err());
	assert!(Options::parse(&["--rooms-mcp".into()]).is_err());
	for plug in PlugName::ALL {
		assert_eq!(PlugName::parse(plug.name()), Some(plug));
	}
	assert_eq!(PlugName::parse("fake"), None);
}
