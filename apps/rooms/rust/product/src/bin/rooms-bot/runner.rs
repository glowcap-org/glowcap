//! Run one harness invocation to its end. The runner owns the process: its
//! own group and that group's record, the deadline, the kill, and a bounded
//! tail of stderr. The adapter only says what each stdout line means, and the
//! runner trusts none of it past its own bounds.
//!
//! The harness gets its prompt only after its group is recorded, so a harness
//! started by a bot killed before the record is written reads end of input.
//! A harness that holds a thread keeps its process across turns, which [`thread`] drives.
mod fold;
mod input;
mod lines;
#[cfg(any(test, feature = "test-support"))]
mod once;
mod reaping;
mod receipts;
pub mod thread;

use super::{
	error::Error,
	group::{self, Group, child_signals},
	harness::{Asking, ExitRule, FailureKind, Invocation, Prepare, Stdin},
	harness_sessions::SHARED_STEM,
	reply::MAX_PARTS,
	rooms::ConversationId,
	store::Log,
};
pub use fold::Finish;
use lines::{LONG_LINE, Lines, Read};
#[cfg(any(test, feature = "test-support"))]
pub use once::run;
use reaping::{Watched, reap};
use rooms_application::room::line::MAX_LINE_BYTES as MAX_REPLY_LINE_BYTES;
use std::{os::unix::process::CommandExt, path::Path, process::Stdio, time::Duration};
use tokio::{
	process::{ChildStdin, ChildStdout, Command},
	signal::unix::Signal as ChildSignal,
	sync::{mpsc, oneshot, watch},
};

mod presence;
pub use presence::{AskerPresence, AskerWatch};

/// Starts the failure for an agent program that did not start.
const COULD_NOT_START: &str = "could not start";
/// The longest stdout line the runner reads. A longer line is skipped whole.
pub(crate) const MAX_LINE_BYTES: usize = 4 * 1024 * 1024;
/// How much of the end of stderr a failure keeps.
const STDERR_TAIL_BYTES: usize = 4096;
/// How long a harness that closed stdout may take to exit before it is killed.
const EXIT_GRACE: Duration = Duration::from_secs(5);
/// The most answer text a run keeps. A reply posts at most [`MAX_PARTS`] lines,
/// so twice that leaves room for the breaks the split drops.
pub const MAX_ANSWER_BYTES: usize = 2 * MAX_PARTS * MAX_REPLY_LINE_BYTES;
/// The longest session id the runner accepts from a harness.
pub const MAX_SESSION_ID_BYTES: usize = 128;

/// What a run shows about the session it was asked to continue. A failure
/// says nothing about the session unless the process ran without ever giving
/// a sign that it worked.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Heard {
	/// The process never started, so nothing was tried.
	NeverRan,
	/// The process ran and said nothing but failures. An agent does this with
	/// a session it cannot find.
	Silent,
	/// The run named the session to resume next time, or began work, so the
	/// stored session stands.
	Engaged,
}

#[derive(Debug)]
pub struct Ran {
	pub finish: Finish,
	pub heard: Heard,
	/// The harness session to resume, when the harness named one.
	pub session: Option<String>,
	/// What the runner refused or cut from the harness's output, for the log.
	pub notes: Vec<String>,
}

type SessionObserver<'a> = Option<Box<dyn FnOnce(&str) -> Result<(), Error> + 'a>>;

/// What a run is told from outside while it works.
pub struct Told<'a> {
	/// What the turn's asker says next, for a harness that holds a thread.
	said: mpsc::Receiver<String>,
	/// Holds true once a reader called the turn off.
	called_off: watch::Receiver<bool>,
	/// What readers answer, by the request's key. A feed that stops closes
	/// the channel after its accepted answers.
	replied: Option<mpsc::Receiver<RequestedAnswer>>,
	answering: Answering,
	accepts_answer_to: Option<&'a dyn Fn(&str) -> bool>,
	operator_listing: Option<watch::Receiver<OperatorListing>>,
	allow_pending_operator: bool,
	/// How long a request a reader can answer waits before it is declined.
	wait: Duration,
	asker: Option<Box<dyn Fn() -> Option<AskerWatch> + 'a>>,
	direct: Option<super::engine::DirectRun<'a>>,
	session_opened: SessionObserver<'a>,
	/// Whether a run that holds no thread must name the session it resumed.
	#[cfg(any(test, feature = "test-support"))]
	confirm_resume: bool,
}

/// A reader's answer to the request a key names, or none to decline it.
pub type Replied = (String, Option<rooms_application::live::transcript::Answer>);

/// An answer awaiting a decision from the running turn.
pub struct RequestedAnswer {
	pub reply: Replied,
	pub accepted: oneshot::Sender<AnswerDelivery>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AnswerDelivery {
	/// The originating turn recorded the answer, and the response it gave,
	/// when it gave one, was written and its write confirmed.
	Sent,
	/// The request had already settled. No response was written.
	Settled,
	/// The response consumed its request ID, but its write went unconfirmed.
	Unconfirmed,
}

/// Which requests a reader can answer, because the turn handed someone the
/// word their controls are marked with. A request nobody can answer is
/// declined when it is asked.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Answering {
	pub questions: bool,
	pub approvals: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OperatorListing {
	Pending,
	Restoring,
	Listed { restored: bool },
	Unavailable,
}

impl OperatorListing {
	fn can_wait(self, allow_pending: bool) -> bool {
		match self {
			Self::Pending => allow_pending,
			Self::Restoring | Self::Listed { .. } => true,
			Self::Unavailable => false,
		}
	}
}

impl Answering {
	fn waits(self, asking: Asking) -> bool {
		match asking {
			Asking::Question => self.questions,
			Asking::Approval => self.approvals,
		}
	}
}

impl<'a> Told<'a> {
	/// A run told `said`, which `called_off` ends when a reader can call the
	/// turn off. It answers no request until [`Told::answered`].
	pub fn new(said: mpsc::Receiver<String>, called_off: Option<watch::Receiver<bool>>) -> Self {
		Self {
			said,
			// A receiver whose sender is gone never holds true.
			called_off: called_off.unwrap_or_else(|| watch::channel(false).1),
			replied: None,
			answering: Answering::default(),
			accepts_answer_to: None,
			operator_listing: None,
			allow_pending_operator: false,
			wait: Duration::ZERO,
			asker: None,
			direct: None,
			session_opened: None,
			#[cfg(any(test, feature = "test-support"))]
			confirm_resume: false,
		}
	}

	/// This run, with the requests `answering` names waiting at most `wait`
	/// for what readers reply in `replied`.
	pub fn answered(self, replied: mpsc::Receiver<RequestedAnswer>, answering: Answering, wait: Duration) -> Self {
		Self {
			replied: Some(replied),
			answering,
			wait,
			..self
		}
	}

	/// Observe later listings even if the turn cannot wait for the initial one.
	pub fn listing(mut self, listing: watch::Receiver<OperatorListing>, allow_pending: bool) -> Self {
		self.operator_listing = Some(listing);
		self.allow_pending_operator = allow_pending;
		self
	}

	/// Verify that the sink placed each request before the runner waits for it.
	pub fn checking_requests(mut self, accepts_answer_to: &'a dyn Fn(&str) -> bool) -> Self {
		self.accepts_answer_to = Some(accepts_answer_to);
		self
	}

	pub fn observing(self, asker: impl Fn() -> Option<AskerWatch> + 'a) -> Self {
		Self {
			asker: Some(Box::new(asker)),
			..self
		}
	}

	pub fn continuing(mut self, direct: Option<super::engine::DirectRun<'a>>) -> Self {
		self.direct = direct;
		self
	}

	#[cfg(any(test, feature = "test-support"))]
	pub fn confirming_resume(mut self, required: bool) -> Self {
		self.confirm_resume = required;
		self
	}

	pub fn observing_session(mut self, opened: impl FnOnce(&str) -> Result<(), Error> + 'a) -> Self {
		self.session_opened = Some(Box::new(opened));
		self
	}
}

/// Where a run happens, where its group is recorded, the log that hears
/// what no turn does, and where the settings members choose in it go.
pub struct Place<'a> {
	pub workdir: &'a Path,
	pub groups: &'a Path,
	/// Whose agent runs here, which names its record in `groups`.
	pub whose: Whose<'a>,
	pub log: &'a Log,
	pub chosen: &'a crate::bot::harness::Choices,
	/// How the harness's exit reads, for the task that holds its process.
	pub exit: ExitRule,
}

/// Whose agent a run is: the session every conversation shares, or one
/// conversation's own, kept under the record `stem`.
#[derive(Clone, Copy, Debug)]
pub enum Whose<'a> {
	Shared,
	Conversation { id: &'a ConversationId, stem: &'a str },
}

impl Whose<'_> {
	/// The name the agent's records are kept under.
	pub fn record(&self) -> &str {
		match self {
			Whose::Shared => SHARED_STEM,
			Whose::Conversation { stem, .. } => stem,
		}
	}
}

/// The agent's session as the bot's log names it.
impl std::fmt::Display for Whose<'_> {
	fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
		match self {
			Whose::Shared => f.write_str("the shared session"),
			Whose::Conversation { id, .. } => write!(f, "conversation {id}"),
		}
	}
}

/// A harness started in its own recorded group, with its stderr tail being
/// read and its input not yet written.
struct Spawned<T> {
	child_signal: ChildSignal,
	stdout: ChildStdout,
	stdin: ChildStdin,
	/// What the harness reads on its input, with everything that can fail done.
	planned: T,
	watched: Watched,
}

/// Start the harness with its input planned by `plan`, or the finished
/// [`Ran`] that says it could not start or was never to. Everything that can
/// fail on the bot's side happens before the harness starts, and a failure to
/// watch or record the group returns an error before the caller writes the
/// harness its prompt.
fn spawn<T>(
	invocation: Invocation,
	place: &Place<'_>,
	shutdown: &watch::Receiver<bool>,
	receipts: Option<receipts::Receipts>,
	plan: impl FnOnce(Stdin) -> Result<T, Error>,
) -> Result<Result<Spawned<T>, Ran>, Error> {
	let failed = |detail: String| Ran {
		finish: Finish::Failed(FailureKind::Crash, detail),
		heard: Heard::NeverRan,
		session: None,
		notes: Vec::new(),
	};
	if *shutdown.borrow() {
		return Ok(Err(Ran {
			finish: Finish::Cancelled,
			heard: Heard::NeverRan,
			session: None,
			notes: Vec::new(),
		}));
	}
	group::require_vacant(place.groups, place.whose.record())?;
	let planned = plan(invocation.stdin)?;
	if let Err(reason) = Prepare::all(&invocation.prepare) {
		return Ok(Err(failed(format!(
			"could not prepare {}: {reason}",
			invocation.program.to_string_lossy()
		))));
	}
	let mut command = Command::new(&invocation.program);
	command
		.args(&invocation.args)
		.envs(invocation.env.iter().map(|(key, value)| (key, value)))
		.current_dir(place.workdir)
		.stdin(Stdio::piped())
		.stdout(Stdio::piped())
		.stderr(Stdio::piped());
	command.as_std_mut().process_group(0);
	let child_signal = child_signals().map_err(Error::io("subscribing to harness exits"))?;
	let mut child = match command.spawn() {
		Ok(child) => child,
		Err(error) => {
			return Ok(Err(failed(format!(
				"{COULD_NOT_START} {}: {error}",
				invocation.program.to_string_lossy()
			))));
		}
	};
	let Some(leader) = child.id() else {
		return Ok(Err(failed("the harness exited before it could be watched".into())));
	};
	// From here the group is ended when this future ends or is dropped. A
	// group that cannot be recorded has not been given its prompt by then.
	let group = Group::record(place.groups, place.whose.record(), leader)?;
	let stdout = child
		.stdout
		.take()
		.ok_or_else(|| Error::Usage("harness stdout was not piped".into()))?;
	let stdin = child
		.stdin
		.take()
		.ok_or_else(|| Error::Usage("harness stdin was not piped".into()))?;
	let stderr = child.stderr.take();
	let tail = tokio::spawn(async move {
		let Some(stderr) = stderr else { return String::new() };
		receipts::read_tail(stderr, receipts.as_ref(), STDERR_TAIL_BYTES).await
	});
	Ok(Ok(Spawned {
		child_signal,
		stdout,
		stdin,
		planned,
		watched: Watched { child, group, tail },
	}))
}

#[cfg(test)]
mod tests;
