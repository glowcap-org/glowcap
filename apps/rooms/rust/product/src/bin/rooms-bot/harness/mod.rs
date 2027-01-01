//! The bot's side of a coding harness: the registry `--harness` names, a
//! harness's invocation and the thread that speaks to its process, what a
//! run may touch and load, and what a turn's work means once read. Each
//! plug of the bot's own adapter runs through one harness here. The turn
//! runner owns the process, the deadline, and the kill, so a thread is
//! testable from recorded output with no process.
pub(crate) mod acp;
pub mod chosen;
pub(crate) mod lines;
mod mcp;
pub(crate) use mcp::{CALL_WAIT_LIMIT, TIMEOUT_SECONDS as MCP_TIMEOUT_SECONDS};
mod own;
mod prepare;
pub mod sessions;
mod skipped;
mod step;

pub use chosen::{Choices, Chosen, Resume};
pub use own::{Own, adapter_exit};
pub use prepare::Prepare;
use rooms_application::live::transcript::Answer;
use serde::{Deserialize, Serialize};
pub use skipped::{Scanner, Skipped};
use std::{
	ffi::OsString,
	fmt,
	path::{Path, PathBuf},
};
pub use step::{Act, Ask, Asking, Edit, QuestionStatus, Step, Tool};

use crate::adapter::PlugName;

pub use rooms_product::bot_settings::Permission;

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

/// The settings `serve` was asked for that an agent kind may be unable to
/// hold.
#[derive(Clone, Copy, Debug)]
pub struct Requested<'a> {
	pub permission: Permission,
	pub extensions: Extensions,
	/// Whether one agent session serves every conversation.
	pub shared_session: bool,
	pub model: Option<&'a str>,
	pub effort: Option<&'a str>,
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
	/// The harness session to resume, with the settings a member chose in it.
	pub session: Option<Resume>,
	pub workdir: &'a Path,
	/// The bot's home, shared by every conversation, which a safe run may
	/// read and write as well as its working directory.
	pub home: &'a Path,
	/// The inboxes the agent reads the turn's attachments from, when they
	/// lie outside its working directory.
	pub inbox: Option<&'a crate::inbox::Reach>,
	/// Where the adapter keeps its own state for this conversation, beside the
	/// working directory and outside what a safe run may read.
	pub state: &'a Path,
	pub model: Option<&'a str>,
	pub effort: Option<&'a str>,
	pub permission: Permission,
	pub extensions: Extensions,
	/// Whether the turn is a scheduled check-in: a fresh, unsaved session
	/// with no tools, whose system prompt replaces the agent's own.
	pub check_in: bool,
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
	/// The process ended on its own, with the thread as it stood. What the
	/// thread lets go of because of that.
	fn ended(&mut self) -> Ending {
		Ending::default()
	}
}

/// What one line of output means, and the lines to write in answer.
#[derive(Debug, Default, PartialEq)]
pub struct Exchanged {
	pub signals: Vec<Signal>,
	pub lines: Vec<String>,
}

/// What a thread lets go of because its process ended on its own: what the
/// bot keeps of the thread, and the lines `bot.log` hears about why.
#[derive(Debug, Default, PartialEq)]
pub struct Ending {
	pub signals: Vec<Signal>,
	pub logged: Vec<String>,
}

/// What the runner starts for one turn: the program, its arguments and
/// environment, the thread that speaks to it, and the work to finish first.
pub struct Invocation {
	pub program: OsString,
	pub args: Vec<OsString>,
	pub env: Vec<(OsString, OsString)>,
	/// The first turn's prompt, which the thread opens the process's input with.
	pub prompt: String,
	/// The thread the process holds, which stays to take the conversation's
	/// later turns.
	pub thread: Box<dyn Thread>,
	/// Work to finish before the process starts.
	pub prepare: Vec<Prepare>,
	/// The harness session this run asks to continue. A harness that reports a
	/// different session has lost the conversation, and the runner fails the turn.
	pub resume: Option<String>,
}

/// Why a run failed. Each kind is stored and printed under its
/// [`FailureKind::as_str`] name, and the guide names every kind by it, which
/// `the_guide_names_every_kind_of_failure_by_its_stored_name` holds, so a
/// rename starts there.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum FailureKind {
	SignIn,
	UsageLimit,
	Declined,
	UnsupportedSessionScope,
	/// The agent's service failed or could not be reached.
	Outage,
	/// The agent runs elsewhere and is not listening for the bot.
	Unattended,
	Crash,
}

impl FailureKind {
	/// Every kind, which `every_kind_is_listed` holds.
	pub const ALL: [Self; 7] = [
		Self::SignIn,
		Self::UsageLimit,
		Self::Declined,
		Self::UnsupportedSessionScope,
		Self::Outage,
		Self::Unattended,
		Self::Crash,
	];

	/// The name the kind is stored and printed under, and `bot fail --kind`
	/// takes.
	pub fn as_str(self) -> &'static str {
		match self {
			Self::SignIn => "sign-in",
			Self::UsageLimit => "usage-limit",
			Self::Declined => "declined",
			Self::UnsupportedSessionScope => "unsupported-session-scope",
			Self::Outage => "outage",
			Self::Unattended => "unattended",
			Self::Crash => "crash",
		}
	}
	/// The kind `name` names, or none.
	pub fn parse(name: &str) -> Option<Self> {
		Self::ALL.into_iter().find(|kind| kind.as_str() == name)
	}
	/// Words for the line the bot posts when a turn fails this way.
	pub fn label(self) -> &'static str {
		match self {
			Self::SignIn => "the agent refused its sign-in",
			Self::UsageLimit => "the agent hit a usage limit",
			Self::Declined => "the agent declined the request",
			Self::UnsupportedSessionScope => "the bot's agent does not support a shared Rooms session",
			Self::Outage => "the agent's service failed",
			Self::Unattended => "no agent is answering for this bot",
			Self::Crash => "the agent stopped unexpectedly",
		}
	}
	/// The kind whose [`FailureKind::label`] is `note`, which the ledger keeps
	/// as the note of a run that failed that way.
	pub fn of_label(note: &str) -> Option<Self> {
		Self::ALL.into_iter().find(|kind| kind.label() == note)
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
			Self::SignIn => "Sign the agent in again, as the user that runs it",
			Self::UsageLimit => "Wait for the usage limit to reset, or give the agent another plan or model",
			Self::Declined => "Read the refusal in bot.log, then check --model, --effort and the agent's own settings",
			Self::UnsupportedSessionScope => {
				"Restart with --session-scope conversation or choose a shared-compatible agent"
			}
			Self::Outage => {
				"Read the error in bot.log and check the agent's service status. The bot tries again on the next message"
			}
			Self::Unattended => {
				"Run glowcap apps rooms bot attend --dir <bot directory> in the agent that answers for this bot. The bot tries again on the next message"
			}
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
	/// The agent is at work on the turn and has nothing new to show for it: a
	/// command it runs printed, or a call's content grew.
	Working,
	/// An answer. A harness that answers again, because more was said to it
	/// as it finished, gives its answers in order.
	Final(String),
	Failure(FailureKind, String),
	/// The provider explicitly reported that this saved session is missing.
	ResumeMissing {
		session: String,
		detail: String,
	},
	/// What the harness reports of its thread rather than of the turn: its
	/// settings, its commands, or how much of its context it uses.
	Thread(rooms_application::agents::thread::Change),
	/// The harness's answer to the setting change asked under `request`: it
	/// made the change, or refused it in its own words.
	SetAnswer {
		request: u64,
		outcome: Result<(), String>,
	},
	/// The settings a member chose in `session` as they now stand, for the
	/// bot to keep with the saved session.
	Chosen {
		session: String,
		chosen: Chosen,
	},
}

/// The name of every harness this build can run.
pub fn names() -> impl Iterator<Item = &'static str> {
	PlugName::ALL.iter().map(|plug| plug.name())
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
pub fn present(harness: &Own, path: Option<&std::ffi::OsStr>) -> Result<Option<PathBuf>, String> {
	let Some(program) = harness.program() else {
		return Ok(None);
	};
	let program = PathBuf::from(program);
	if program.components().count() > 1 {
		return if runnable(&program) {
			Ok(Some(program))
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
		.find(|candidate| runnable(candidate)).map(Some)
		.ok_or_else(|| {
			format!(
				"--harness {} runs {program}, and no executable of that name is on this process's PATH ({}). Install {program} where the bot runs, in the container image for a container, and sign the agent in",
				harness.name(),
				path.to_string_lossy(),
				program = program.display()
			)
		})
}

/// The harness `--harness` names: a plug of the bot's own adapter, built
/// for the `glowcap` executable a safe run may use.
pub fn lookup(name: &str, glowcap: &Path) -> Result<Own, UnknownHarness> {
	let plug = PlugName::parse(name).ok_or_else(|| UnknownHarness(name.into()))?;
	Ok(Own::new(plug, glowcap))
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
				FailureKind::Outage => Some(FailureKind::Unattended),
				FailureKind::Unattended => Some(FailureKind::Crash),
				FailureKind::Crash => None,
			};
		}
		all
	}

	#[test]
	fn every_kind_is_listed() {
		assert_eq!(every_kind(), FailureKind::ALL);
	}

	/// A kind's label reads back as the kind, so the turn that resumes
	/// after a restart names the failure it last had.
	#[test]
	fn a_kind_is_found_again_from_its_label_and_from_its_name() {
		for kind in FailureKind::ALL {
			assert_eq!(FailureKind::of_label(kind.label()), Some(kind));
			assert_eq!(FailureKind::parse(kind.as_str()), Some(kind));
			assert_eq!(serde_json::json!(kind), kind.as_str(), "the stored name");
		}
		assert_eq!(FailureKind::parse("crashed"), None);
		assert_eq!(FailureKind::of_label("the work was cut off"), None);
	}

	/// A refusal of the agent's sign-in reaches the bot's client as a refusal
	/// its adapter reports: one that says so, or a provider's status. Each reads as a sign-in failure.
	/// The words hold a credential here, and the log line of the failure
	/// holds none of them, whichever way they came.
	#[test]
	fn a_sign_in_refusal_from_any_adapter_reaches_the_log_as_its_label_alone() {
		use acp::rpc::{AUTH_REQUIRED, Refusal};
		const SECRET: &str = "sk-secret-credential";
		let refusals = [
			(
				"an adapter's refusal",
				Refusal::new(AUTH_REQUIRED, format!("{SECRET} Please run /login")),
			),
			(
				"a provider's status",
				acp::provider_refusal(401, &format!("401: Unauthorized {SECRET}")).unwrap(),
			),
		];
		for (from, refusal) in refusals {
			let (kind, detail) = (acp::refusal_kind(&refusal), refusal.message);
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
		for kind in FailureKind::ALL {
			let name = kind.as_str();
			assert!(guide.contains(&format!("`{name}`")), "the guide does not name `{name}`");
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
		let refused = present(&claude, Some(&path)).unwrap_err();
		assert!(
			refused.contains("--harness claude runs claude-agent-acp")
				&& refused.contains(&holder.display().to_string()),
			"{refused}"
		);
		std::fs::write(holder.join("claude-agent-acp"), "").unwrap();
		assert!(
			present(&claude, Some(&path)).is_err(),
			"a file that is not executable is no agent"
		);
		std::fs::set_permissions(holder.join("claude-agent-acp"), std::fs::Permissions::from_mode(0o755)).unwrap();
		assert_eq!(
			present(&claude, Some(&path)).unwrap(),
			Some(holder.join("claude-agent-acp"))
		);
		assert!(present(&claude, None).is_err());
	}
}
