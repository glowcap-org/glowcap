//! The bot's own ACP adapter, run as `rooms-bot adapter <plug>`. It speaks
//! the one ACP profile the bot speaks on its standard input and output, and
//! runs one harness through the plug named. `pi` runs Pi through the Pi
//! plug. `claude` runs Claude Code's published adapter and `codex` runs
//! Codex's, each through the relay of a published adapter with the value
//! its own module builds. `external` starts no agent: it reaches one that
//! is already running and attends the bot. A test build adds `scripted`, which runs the
//! bot's scripted agent through the same relay. The bot starts one for each
//! conversation's thread and for each scheduled check-in, and any client of
//! the profile can start one too.
//!
//! [`Options`] set what the run may do. A plug refuses a run its harness
//! cannot hold when the session opens, and [`PlugName::supports`] says the same
//! before the bot serves its first turn.
mod agent;
mod claude;
pub(crate) mod codex;
pub mod external;
mod io;
pub mod pi;
mod plug;
mod published;
#[cfg(test)]
pub mod replay;
#[cfg(any(test, feature = "test-support"))]
mod scripted;

use super::{
	Error,
	harness::{Extensions, Permission, Requested, acp},
	inbox::Reach,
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
	/// An agent the bot does not start.
	External,
	/// The bot's scripted agent, in a test build.
	#[cfg(any(test, feature = "test-support"))]
	Scripted,
}

impl PlugName {
	#[cfg(not(any(test, feature = "test-support")))]
	pub const ALL: &[PlugName] = &Self::PRODUCTION;
	#[cfg(any(test, feature = "test-support"))]
	pub const ALL: &[PlugName] = &{
		let [claude, codex, pi, external] = Self::PRODUCTION;
		[claude, codex, pi, external, PlugName::Scripted]
	};
	/// The plugs every build runs.
	const PRODUCTION: [PlugName; 4] = [PlugName::Claude, PlugName::Codex, PlugName::Pi, PlugName::External];

	pub fn parse(name: &str) -> Option<Self> {
		Self::ALL.iter().copied().find(|plug| plug.name() == name)
	}

	pub fn name(self) -> &'static str {
		match self {
			PlugName::Claude => "claude",
			PlugName::Codex => "codex",
			PlugName::Pi => "pi",
			PlugName::External => external::NAME,
			#[cfg(any(test, feature = "test-support"))]
			PlugName::Scripted => "scripted",
		}
	}

	/// The program the plug starts: a name found on `PATH`, or the scripted
	/// agent's path beside this executable.
	pub fn program(self) -> Option<OsString> {
		Some(match self {
			PlugName::Claude => claude::PROGRAM.into(),
			PlugName::Codex => codex::PROGRAM.into(),
			PlugName::Pi => pi::PROGRAM.into(),
			PlugName::External => return None,
			#[cfg(any(test, feature = "test-support"))]
			PlugName::Scripted => scripted::program(),
		})
	}

	/// Whether the plug's agent ends its turn with a command. The bot starts
	/// no program for it, so it never sees the agent's final message.
	pub fn answers_by_command(self) -> bool {
		self.program().is_none()
	}

	/// Why the plug cannot hold what `serve` was asked for, for a bot whose
	/// home is `home` and whose actions run `glowcap`. The plug refuses the
	/// same permission and extensions when its session opens.
	pub fn supports(self, asked: Requested<'_>, home: &Path, glowcap: &Path) -> Result<(), String> {
		acp::text_home(home)?;
		let Requested {
			permission, extensions, ..
		} = asked;
		match self {
			PlugName::Claude => claude::supports(permission, extensions, home, glowcap, claude::skips_withheld_here()),
			PlugName::Codex => codex::supports(permission, extensions).map(drop),
			PlugName::Pi => pi::Pi::supports(permission).map_err(str::to_owned),
			PlugName::External => external::holds(asked).map_err(str::to_owned),
			#[cfg(any(test, feature = "test-support"))]
			PlugName::Scripted => Ok(()),
		}
	}

	/// Whether the plug opens a scheduled check-in: a fresh, unsaved
	/// session with no tools, whose system prompt replaces the agent's own.
	pub fn checks_in(self) -> bool {
		self.no_check_in().is_none()
	}

	/// Why the plug opens no scheduled check-in, or `None` when it opens one.
	fn no_check_in(self) -> Option<&'static str> {
		match self {
			PlugName::Claude | PlugName::Pi => None,
			PlugName::Codex => Some(codex::NO_CHECK_IN),
			PlugName::External => Some(external::NO_CHECK_IN),
			#[cfg(any(test, feature = "test-support"))]
			PlugName::Scripted => None,
		}
	}

	/// Why the plug refuses every session of a run with `options`: they ask
	/// for a scheduled check-in the plug does not open.
	fn refuses(self, options: &Options) -> Option<&'static str> {
		self.no_check_in().filter(|_| options.check_in)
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
	/// `--inbox <dir>` or `--inboxes <work-dir>`: the files the turn's
	/// messages attach, which a safe run may read. The first names one
	/// conversation's inbox, and the second every conversation's inbox under
	/// the bot's work directory, for a session that serves them all.
	pub inbox: Option<Reach>,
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
				"--inbox" | "--inboxes" if options.inbox.is_some() => {
					return Err("adapter takes one of --inbox and --inboxes, once".into());
				}
				"--inbox" => options.inbox = Some(Reach::One(value.into())),
				"--inboxes" => options.inbox = Some(Reach::Every(value.into())),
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
		] {
			if let Some(path) = path {
				args.extend([option.into(), path.into()]);
			}
		}
		match &self.inbox {
			Some(Reach::One(inbox)) => args.extend(["--inbox".into(), inbox.into()]),
			Some(Reach::Every(work)) => args.extend(["--inboxes".into(), work.into()]),
			None => {}
		}
		if self.check_in {
			args.push("--check-in".into());
		}
		args
	}
}

/// Run the adapter `args` names until its client closes its input or its
/// session is over.
pub async fn run(args: &[String]) -> Result<(), Error> {
	let [name, options @ ..] = args else {
		let names: Vec<&str> = PlugName::ALL.iter().map(|plug| plug.name()).collect();
		return Err(Error::Usage(format!("adapter names its plug: {}", names.join(", "))));
	};
	let plug = PlugName::parse(name).ok_or_else(|| Error::Usage(format!("adapter has no plug named {name:?}")))?;
	let options = Options::parse(options).map_err(Error::Usage)?;
	if let Some(reason) = plug.refuses(&options) {
		// A relay with no launch starts no harness and refuses every session
		// with the reason, whichever plug was named.
		let refusing = published::Published::new(Err(reason.into()));
		return io::serve(agent::Agent::new(plug.name(), refusing)).await;
	}
	match plug {
		PlugName::Pi => {
			let user_home = std::env::var_os("HOME").map(PathBuf::from);
			io::serve(agent::Agent::new(plug.name(), pi::Pi::new(options, user_home))).await
		}
		PlugName::External => io::serve(agent::Agent::new(plug.name(), external::External::new(options))).await,
		PlugName::Claude => {
			let relay = published::Published::new(claude::launch(&options));
			io::serve(agent::Agent::new(plug.name(), relay)).await
		}
		PlugName::Codex => {
			let relay = published::Published::new(codex::launch(&options, codex::sign_in()));
			io::serve(agent::Agent::new(plug.name(), relay)).await
		}
		#[cfg(any(test, feature = "test-support"))]
		PlugName::Scripted => {
			let relay = published::Published::new(Ok(scripted::launch(&options)));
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
		inbox: Some(Reach::One("/w/bot/work/c1/inbox".into())),
		check_in: true,
	};
	let line = |options: &Options| -> Vec<String> {
		options
			.args()
			.iter()
			.map(|arg| arg.to_string_lossy().into_owned())
			.collect()
	};
	assert_eq!(Options::parse(&line(&options)), Ok(options.clone()));
	let shared = Options {
		inbox: Some(Reach::Every("/w/bot/work".into())),
		..options
	};
	let args = line(&shared);
	assert!(
		args.windows(2).any(|pair| pair == ["--inboxes", "/w/bot/work"]),
		"{args:?}"
	);
	assert_eq!(Options::parse(&args), Ok(shared));
	let both = ["--inbox", "/w/bot/work/c1/inbox", "--inboxes", "/w/bot/work"].map(String::from);
	assert!(Options::parse(&both).is_err());
	assert_eq!(Options::parse(&[]), Ok(Options::default()));
	assert!(Options::parse(&["--permission".into()]).is_err());
	assert!(Options::parse(&["--rooms-mcp".into()]).is_err());
	for &plug in PlugName::ALL {
		assert_eq!(PlugName::parse(plug.name()), Some(plug));
	}
	assert_eq!(PlugName::parse("scripted-agent"), None);
}

#[cfg(test)]
#[test]
fn a_check_in_is_refused_by_the_plug_that_opens_none() {
	let check_in = Options {
		check_in: true,
		..Options::default()
	};
	for &plug in PlugName::ALL {
		assert_eq!(plug.refuses(&Options::default()), None, "{}", plug.name());
		let refused = plug.refuses(&check_in);
		assert_eq!(refused.is_none(), plug.checks_in(), "{}", plug.name());
	}
	assert_eq!(
		PlugName::Codex.refuses(&check_in),
		Some("Codex runs no scheduled check-in, because its adapter cannot replace Codex's own instructions")
	);
}
