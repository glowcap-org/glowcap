//! A coding harness as the bot sees it: an argument builder and a line
//! parser. The turn runner owns the process, the deadline, and the kill, so
//! an adapter is testable from recorded output with no process.
pub(crate) mod acp;
mod claude;
mod codex;
#[cfg(any(test, feature = "test-support"))]
mod fake;
pub(crate) mod lines;
mod mcp;
pub(crate) use mcp::CALL_WAIT_LIMIT;
mod messages;
mod pi;
mod skipped;
mod step;

pub use messages::Messages;
use rooms_application::live::transcript::Answer;
use serde::{Deserialize, Serialize};
pub use skipped::{Scanner, Skipped};
use std::{
	ffi::OsString,
	fmt,
	path::{Path, PathBuf},
};
pub use step::{Act, Ask, Asking, Edit, QuestionStatus, Step, Tool};

/// What a harness may touch. `Safe` lets it read and write inside its working
/// directory and its home, and run the bot's own glowcap actions, and an adapter that cannot
/// hold its harness to that refuses it. `Full` is an operator choice.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Permission {
	#[default]
	Safe,
	Full,
}

impl Permission {
	/// The name `--permission` takes and `status` shows.
	pub fn as_str(self) -> &'static str {
		match self {
			Self::Safe => "safe",
			Self::Full => "full",
		}
	}
	/// The permission `--permission` names, or none.
	pub fn parse(name: &str) -> Option<Self> {
		match name {
			"safe" => Some(Self::Safe),
			"full" => Some(Self::Full),
			_ => None,
		}
	}
}

/// What a harness loads of what its operator installed in it, whatever the
/// agent calls those: extensions, skills, plugins, hooks, MCP servers. `None`
/// runs the agent as it ships, with its sign-in and its model. `Installed` is
/// an operator choice, and an adapter that cannot load them refuses it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Extensions {
	#[default]
	None,
	Installed,
}

impl Extensions {
	/// The name `--extensions` takes and `status` shows.
	pub fn as_str(self) -> &'static str {
		match self {
			Self::None => "none",
			Self::Installed => "installed",
		}
	}
	/// The choice `--extensions` names, or none.
	pub fn parse(name: &str) -> Option<Self> {
		[Self::None, Self::Installed]
			.into_iter()
			.find(|extensions| extensions.as_str() == name)
	}
}

/// One turn's inputs.
pub struct Turn<'a> {
	pub prompt: &'a str,
	pub system: &'a str,
	/// The harness session to resume.
	pub session: Option<&'a str>,
	pub workdir: &'a Path,
	/// The bot's home, shared by every conversation, which a safe run may
	/// read and write as well as its working directory.
	pub home: &'a Path,
	/// The conversation's managed inbox when it lives outside the working directory.
	pub inbox: Option<&'a Path>,
	/// Where the adapter keeps its own state for this conversation, beside the
	/// working directory and outside what a safe run may read.
	pub state: &'a Path,
	pub model: Option<&'a str>,
	pub permission: Permission,
	pub extensions: Extensions,
}

/// Directory work a harness needs before it starts. The runner does it, so an
/// adapter stays free of file system effects.
#[derive(Debug, PartialEq, Eq)]
pub enum Prepare {
	/// Create the directory and its parents.
	Dir(PathBuf),
	/// Make `at` a symbolic link to `target`. The target must exist.
	Link { target: PathBuf, at: PathBuf },
	/// Write `contents` to `at`, replacing what was there.
	File { at: PathBuf, contents: String },
}

/// The conversation one run holds with a harness whose input stays open
/// while it works. The runner names each message, writes the lines the
/// exchange returns, and ends the input once the exchange is settled and
/// nothing waits to be said. An exchange does no I/O, so it is tested from
/// recorded output with no process.
pub trait Exchange: Send {
	/// The lines that start the harness's input, with the prompt named `id`.
	fn open(&mut self, id: &str, prompt: &str) -> Vec<String>;
	/// The lines that tell the working harness `text`, named `id`.
	fn say(&mut self, id: &str, text: &str) -> Vec<String>;
	/// Read one line of the harness's output.
	fn read(&mut self, harness: &dyn Harness, line: &str) -> Vec<Signal>;
	/// Whether the harness has answered everything said and nothing is held.
	/// The run has no answer until it is.
	fn settled(&self) -> bool;
}

/// The conversation a harness holds with the bot over one process, across
/// turns. The thread's driver names each message, writes the lines the thread
/// returns, and reads every line the process writes through it, between turns
/// too. A turn ends once the thread settles. A failure that says nothing
/// against the process ends only its turn, and the session stays open for the
/// next. Any other failure ends the thread, and the next turn starts a new
/// process. A thread does no I/O, so it is tested from recorded output with
/// no process.
pub trait Thread: Send {
	/// The turn environment the process runs with, for a thread that hands it
	/// to the servers it registers.
	fn carry_environment(&mut self, _environment: &[(OsString, OsString)]) {}
	/// End the prior turn's projection before another audience uses this process.
	/// None of the provider's conversation history is reset.
	fn separate_audience(&mut self) -> bool {
		true
	}
	/// Whether this turn's first prompt is waiting for unrelated provider work.
	fn waiting_for_agent(&self) -> bool {
		false
	}
	/// The lines that start the process's input, with the first turn's prompt
	/// named `id`.
	fn open(&mut self, id: &str, prompt: &str) -> Vec<String>;
	/// The lines that start the next turn with `prompt`, named `id`, or none
	/// when the thread is not [`Thread::ready`].
	fn next(&mut self, id: &str, prompt: &str) -> Option<Vec<String>>;
	/// The lines that tell the turn under way `text`, named `id`. A thread
	/// that cannot write it yet holds it and writes it from [`Thread::read`].
	fn say(&mut self, id: &str, text: &str) -> Vec<String>;
	/// Read one line of the process's output.
	fn read(&mut self, line: &str) -> Exchanged;
	/// Take a line of the process's output too long to read, of which only
	/// `skipped` is known. A request it names is answered so the harness does
	/// not wait on it.
	fn skipped(&mut self, skipped: &Skipped) -> Exchanged;
	/// Whether the turn has answered everything said and nothing is held.
	/// The turn has no answer until it is.
	fn settled(&self) -> bool;
	/// The lines that stop the turn's work and drop what waits to be said,
	/// with the requests the turn's harness made settled undecided. The turn
	/// settles once the harness has stopped. None means the thread has no
	/// session to cancel in, so only ending the process stops it.
	fn cancel(&mut self) -> Option<Exchanged>;
	/// Settle the request `key` names, which an [`Act::Ask`] named, with
	/// `answer`, or decline it with none. A request that already settled
	/// takes nothing.
	fn answer(&mut self, key: &str, answer: Option<Answer>) -> Exchanged;
	/// The response and the private provider-write receipt it waits for, if
	/// the input pipe alone cannot confirm delivery for this thread.
	fn reported_answer(&mut self, key: &str, answer: Option<Answer>) -> (Exchanged, Option<u64>) {
		(self.answer(key, answer), None)
	}
	/// Whether this invocation starts the built-in adapter with its separate
	/// provider-write receipt lane.
	fn provider_answer_receipts(&self) -> bool {
		false
	}
	/// The lines that close the session before the input ends. The thread
	/// settles once the harness answers them, and at once when it has no
	/// session to close.
	fn close(&mut self) -> Vec<String>;
	/// Whether the session is open and no turn is under way, so the next
	/// turn can start.
	fn ready(&self) -> bool;
	/// The line that changes one of the session's settings, between turns or
	/// during one, with the id the harness answers it under, or none when the
	/// session cannot take the change now. The answer comes back as a
	/// [`Signal::SetAnswer`], after the [`Signal::Thread`] that shows a change
	/// the harness made.
	fn set(&mut self, set: &rooms_application::agents::thread::Set) -> Option<(u64, String)>;
	/// The line that tells the harness a caller stopped waiting for the change
	/// it answers under `request`, or none when that change is not waiting. The
	/// caller's place is free at once, and the notice is advisory: the harness
	/// may answer the change anyway, and the thread shows the settings that
	/// answer names.
	fn withdraw_set(&mut self, request: u64) -> Option<String>;
}

/// What one line of output means, and the lines to write in answer.
#[derive(Debug, Default, PartialEq)]
pub struct Exchanged {
	pub signals: Vec<Signal>,
	pub lines: Vec<String>,
}

/// What a harness reads on standard input.
pub enum Stdin {
	/// The prompt, then the end of input.
	Prompt(String),
	/// The prompt as the first message of an exchange, whose input stays open
	/// so more can be said while the harness works.
	Exchange {
		prompt: String,
		exchange: Box<dyn Exchange>,
	},
	/// The prompt as the first turn of a thread, whose process stays to take
	/// the conversation's later turns.
	Thread { prompt: String, thread: Box<dyn Thread> },
}

/// What the runner starts for one turn: the program, its arguments and
/// environment, what it reads on standard input, and the work to finish
/// first.
pub struct Invocation {
	pub program: OsString,
	pub args: Vec<OsString>,
	pub env: Vec<(OsString, OsString)>,
	pub stdin: Stdin,
	/// Work to finish before the process starts.
	pub prepare: Vec<Prepare>,
	/// The harness session this run asks to continue. A harness that reports a
	/// different session has lost the conversation, and the runner fails the turn.
	pub resume: Option<String>,
}

/// Why a run failed. The serde names are stored and printed, and the guide
/// names every kind by its stored name, which
/// `the_guide_names_every_kind_of_failure_by_its_stored_name` holds, so a
/// rename starts there.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum FailureKind {
	#[serde(rename = "sign-in")]
	SignIn,
	#[serde(rename = "usage-limit")]
	UsageLimit,
	#[serde(rename = "declined")]
	Declined,
	#[serde(rename = "unsupported-session-scope")]
	UnsupportedSessionScope,
	/// The agent's service answered with a server error.
	#[serde(rename = "outage")]
	Outage,
	#[serde(rename = "crash")]
	Crash,
}

impl FailureKind {
	/// Words for the line the bot posts when a turn fails this way.
	pub fn label(self) -> &'static str {
		match self {
			Self::SignIn => "the agent refused its sign-in",
			Self::UsageLimit => "the agent hit a usage limit",
			Self::Declined => "the agent declined the request",
			Self::UnsupportedSessionScope => "the bot's agent does not support a shared Rooms session",
			Self::Outage => "the agent's service was unavailable",
			Self::Crash => "the agent stopped unexpectedly",
		}
	}
	/// The kind whose [`FailureKind::label`] is `note`, which the ledger keeps
	/// as the note of a run that failed that way.
	pub fn of_label(note: &str) -> Option<Self> {
		[
			Self::SignIn,
			Self::UsageLimit,
			Self::Declined,
			Self::UnsupportedSessionScope,
			Self::Outage,
			Self::Crash,
		]
		.into_iter()
		.find(|kind| kind.label() == note)
	}
	/// The words `bot.log` keeps for a failed run: its label and the harness's
	/// own `detail`. A sign-in failure's own words may hold a credential, so
	/// only its label is kept. Any other failure's words are the operator's
	/// evidence, and the log bounds and escapes them.
	pub fn logged(self, detail: &str) -> String {
		match self {
			Self::SignIn => self.label().to_owned(),
			_ => format!("{}: {detail}", self.label()),
		}
	}
	/// What the operator does about it. The room is not told.
	pub fn next_step(self) -> &'static str {
		match self {
			Self::SignIn => "Sign the agent in again as the user that runs serve",
			Self::UsageLimit => "Wait for the usage limit to reset, or give the agent another plan or model",
			Self::Declined => "Check --model and the agent's own settings",
			Self::UnsupportedSessionScope => {
				"Restart with --session-scope conversation or choose a shared-compatible agent"
			}
			Self::Outage => "Check the agent's service status, and the bot tries again on the next message",
			Self::Crash => "Read the agent's error in bot.log",
		}
	}
	/// Whether running the same turn again can succeed.
	pub fn retryable(self) -> bool {
		matches!(self, Self::Crash | Self::Outage)
	}
}

/// What one stdout line of the harness means.
#[derive(Debug, PartialEq, Eq)]
pub enum Signal {
	/// The session id to resume next time.
	Session(String),
	/// What the agent did, which also shows that it is at work on the turn.
	Step(Step),
	/// An answer. A harness that answers again, because more was said to it
	/// as it finished, gives its answers in order.
	Final(String),
	Failure(FailureKind, String),
	/// The provider explicitly reported that this saved session is missing.
	ResumeMissing {
		session: String,
		detail: String,
	},
	/// The harness took the message with this name.
	Taken(String),
	/// The harness finished answering, with an answer or a failure. It names
	/// the messages it answered, or names none when it answered every
	/// message it took.
	Answered(Option<Vec<String>>),
	/// What the harness reports of its thread rather than of the turn: its
	/// settings, its commands, or how much of its context it uses.
	Thread(rooms_application::agents::thread::Change),
	/// The harness's answer to the setting change asked under `request`: it
	/// made the change, or refused it in its own words.
	SetAnswer {
		request: u64,
		outcome: Result<(), String>,
	},
}

/// A tool-free, fresh invocation. A harness implements this capability only
/// when its executable can enforce it independently of the model's prompt.
pub trait ScheduledHarness {
	fn scheduled_invocation(&self, turn: &Turn<'_>) -> Invocation;
}
/// One coding agent's adapter.
pub trait Harness {
	fn scheduled(&self) -> Option<&dyn ScheduledHarness> {
		None
	}
	/// The name `--harness` takes.
	fn name(&self) -> &'static str;
	/// The program every invocation runs: a bare name found on `PATH`, or a
	/// path.
	fn program(&self) -> OsString;
	/// Refuse a permission this harness cannot enforce, with the reason an
	/// operator needs. `serve` asks before any turn runs, so a harness never
	/// runs with less confinement than was requested. `home` is the bot's
	/// home, which a safe run may write as well as its working directory.
	fn supports(&self, _permission: Permission, _home: &Path) -> Result<(), String> {
		Ok(())
	}
	/// Refuse a choice of extensions this adapter cannot give, with the
	/// reason an operator needs. `serve` asks before any turn runs. An adapter
	/// runs its agent as it ships unless it says here that it loads more.
	fn loads(&self, extensions: Extensions) -> Result<(), String> {
		match extensions {
			Extensions::None => Ok(()),
			Extensions::Installed => Err("the bot runs this agent only as it ships".into()),
		}
	}
	fn invocation(&self, turn: &Turn<'_>) -> Invocation;
	/// Classify one stdout line. A line that is no event of the harness yields
	/// nothing, and so does one an adapter documents as carrying nothing a
	/// reader needs.
	fn read(&self, line: &str) -> Vec<Signal>;
	/// Whether [`Act::Prose`] and [`Act::Reasoning`] carry a delta to append or
	/// a whole message, which replaces the one before as the text so far.
	fn text_is_delta(&self) -> bool {
		false
	}
	/// Classify an exit that produced no final answer.
	fn exit(&self, code: Option<i32>, stderr_tail: &str) -> Option<(FailureKind, String)>;
	/// Some providers report a missing session only on their diagnostic stream.
	fn resume_missing_at_exit(&self, _asked: &str, _code: Option<i32>, _stderr_tail: &str) -> bool {
		false
	}
}

/// One registry row. Adding an adapter is one file and one row here. `build`
/// receives the absolute path of the `glowcap` executable a safe harness may run.
struct Adapter {
	name: &'static str,
	build: fn(&Path) -> Box<dyn Harness>,
}

const ADAPTERS: &[Adapter] = &[
	Adapter {
		name: "claude",
		build: |glowcap| Box::new(claude::Claude::new(glowcap)),
	},
	Adapter {
		name: "codex",
		build: |glowcap| Box::new(codex::Codex::from_environment(mcp::Server::new(glowcap))),
	},
	Adapter {
		name: "pi",
		build: |glowcap| {
			Box::new(pi::Pi {
				rooms: mcp::Server::new(glowcap),
			})
		},
	},
	Adapter {
		name: acp::CLAUDE.name,
		build: |glowcap| Box::new(acp::CLAUDE.with_rooms(glowcap)),
	},
	Adapter {
		name: acp::CODEX.name,
		build: |glowcap| Box::new(acp::CODEX.with_rooms(glowcap)),
	},
	#[cfg(any(test, feature = "test-support"))]
	Adapter {
		name: "fake",
		build: |_| Box::new(fake::Fake),
	},
	#[cfg(any(test, feature = "test-support"))]
	Adapter {
		name: acp::FAKE.name,
		build: |_| Box::new(acp::FAKE),
	},
];

/// The name of every harness this build can run.
pub fn names() -> impl Iterator<Item = &'static str> {
	ADAPTERS.iter().map(|adapter| adapter.name)
}

/// A `--harness` name no adapter has.
#[derive(Debug)]
pub struct UnknownHarness(String);

impl fmt::Display for UnknownHarness {
	fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
		let names: Vec<_> = names().collect();
		write!(f, "unknown harness {:?}. Choose one of: {}", self.0, names.join(", "))
	}
}

/// Whether `at` is an existing regular file someone may execute.
pub fn runnable(at: &Path) -> bool {
	use std::os::unix::fs::PermissionsExt;
	std::fs::metadata(at).is_ok_and(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
}

/// Where `harness`'s program is, found the way the runner's spawn finds it: a
/// path as itself, and a bare name in each `PATH` directory in turn. The
/// refusal names the program and where it was looked for.
pub fn present(harness: &dyn Harness, path: Option<&std::ffi::OsStr>) -> Result<PathBuf, String> {
	let program = PathBuf::from(harness.program());
	if program.components().count() > 1 {
		return if runnable(&program) {
			Ok(program)
		} else {
			Err(format!(
				"the agent program {} is not an executable file",
				program.display()
			))
		};
	}
	let path = path.unwrap_or_default();
	std::env::split_paths(path)
		.map(|directory| directory.join(&program))
		.find(|candidate| runnable(candidate))
		.ok_or_else(|| {
			format!(
				"--harness {} runs {}, and no executable of that name is on this process's PATH ({}). Install the agent where the bot runs, in the container image for a container, and sign it in",
				harness.name(),
				program.display(),
				path.to_string_lossy()
			)
		})
}

/// The adapter `--harness` names, built for the `glowcap` executable a safe
/// run may use.
pub fn lookup(name: &str, glowcap: &Path) -> Result<Box<dyn Harness>, UnknownHarness> {
	ADAPTERS
		.iter()
		.find(|adapter| adapter.name == name)
		.map(|adapter| (adapter.build)(glowcap))
		.ok_or_else(|| UnknownHarness(name.into()))
}

#[cfg(test)]
mod tests {
	use super::*;
	use std::os::unix::fs::PermissionsExt;

	/// Every kind, walked by a match with no wildcard arm: a new variant does
	/// not compile until it has its place in the chain.
	fn every_kind() -> Vec<FailureKind> {
		let mut all = Vec::new();
		let mut next = Some(FailureKind::SignIn);
		while let Some(kind) = next {
			all.push(kind);
			next = match kind {
				FailureKind::SignIn => Some(FailureKind::UsageLimit),
				FailureKind::UsageLimit => Some(FailureKind::Declined),
				FailureKind::Declined => Some(FailureKind::UnsupportedSessionScope),
				FailureKind::UnsupportedSessionScope => Some(FailureKind::Outage),
				FailureKind::Outage => Some(FailureKind::Crash),
				FailureKind::Crash => None,
			};
		}
		all
	}

	/// A kind's stored name reads back as the kind, so the turn that resumes
	/// after a restart names the failure it last had.
	#[test]
	fn a_kind_is_found_again_from_its_label() {
		for kind in every_kind() {
			assert_eq!(FailureKind::of_label(kind.label()), Some(kind));
		}
		assert_eq!(FailureKind::of_label("the work was cut off"), None);
	}

	/// A refusal of the agent's sign-in reaches the bot as the words of its
	/// error output or its stream, and each adapter reads it as a sign-in
	/// failure. The words hold a credential here, and the log line of the
	/// failure holds none of them, whichever adapter and stream carried them.
	#[test]
	fn a_sign_in_refusal_from_any_adapter_reaches_the_log_as_its_label_alone() {
		const SECRET: &str = "sk-secret-credential";
		let glowcap = Path::new("/opt/glowcap");
		let stream =
			format!(r#"{{"type":"result","subtype":"success","is_error":true,"result":"{SECRET} Please run /login"}}"#);
		let refusals: Vec<(&str, FailureKind, String)> = vec![
			{
				let (kind, detail) = lookup("pi", glowcap)
					.unwrap()
					.exit(Some(1), &format!("No API key found for {SECRET}"))
					.unwrap();
				("pi's error output", kind, detail)
			},
			{
				let (kind, detail) = lookup("codex", glowcap)
					.unwrap()
					.exit(Some(1), &format!("unexpected status 401 Unauthorized: {SECRET}"))
					.unwrap();
				("codex's error output", kind, detail)
			},
			{
				let signals = lookup("claude", glowcap).unwrap().read(&stream);
				let Some(Signal::Failure(kind, detail)) = signals.into_iter().next() else {
					panic!("claude's refusal was not a failure");
				};
				("claude's stream", kind, detail)
			},
		];
		for (from, kind, detail) in refusals {
			assert_eq!(kind, FailureKind::SignIn, "{from}");
			assert!(detail.contains(SECRET), "{from}: the words no longer reach the failure");
			let line = kind.logged(&detail);
			assert!(!line.contains(SECRET), "the log line holds {from}'s words");
			assert_eq!(line, kind.label());
		}
		assert!(FailureKind::Crash.logged("exit 1: boom").ends_with("boom"));
	}

	#[test]
	fn the_guide_names_every_kind_of_failure_by_its_stored_name() {
		let guide = include_str!("../../../../../../../../docs/rooms/bot.md");
		for kind in every_kind() {
			let name = serde_json::to_string(&kind).unwrap().replace('"', "");
			assert!(guide.contains(&format!("`{name}`")), "the guide does not name `{name}`");
		}
	}

	#[test]
	fn every_adapter_answers_to_the_name_its_row_gives_it() {
		for adapter in ADAPTERS {
			assert_eq!((adapter.build)(Path::new("/bin/glowcap")).name(), adapter.name);
		}
	}

	#[test]
	fn an_agent_is_found_on_path_or_refused_by_name() {
		let scratch = rooms_testing::scratch::Scratch::create("bot-agent-path");
		let (empty, holder) = (scratch.join("empty"), scratch.join("bin"));
		std::fs::create_dir_all(&empty).unwrap();
		std::fs::create_dir_all(&holder).unwrap();
		let claude = lookup("claude", Path::new("/opt/glowcap")).unwrap();
		let path = std::env::join_paths([&empty, &holder]).unwrap();
		let refused = present(&*claude, Some(&path)).unwrap_err();
		assert!(
			refused.contains("--harness claude runs claude") && refused.contains(&holder.display().to_string()),
			"{refused}"
		);
		std::fs::write(holder.join("claude"), "").unwrap();
		assert!(
			present(&*claude, Some(&path)).is_err(),
			"a file that is not executable is no agent"
		);
		std::fs::set_permissions(holder.join("claude"), std::fs::Permissions::from_mode(0o755)).unwrap();
		assert_eq!(present(&*claude, Some(&path)).unwrap(), holder.join("claude"));
		assert!(present(&*claude, None).is_err());
	}
}

#[cfg(test)]
mod scheduled_tests;
