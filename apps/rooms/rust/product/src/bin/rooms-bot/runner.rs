//! Run one harness invocation to its end. The runner owns the process: its
//! own group and that group's record, the deadline, the kill, and a bounded
//! tail of stderr. The adapter only says what each stdout line means, and the
//! runner trusts none of it past its own bounds.
//!
//! The harness gets its prompt only after its group is recorded, so a harness
//! started by a bot killed before the record is written reads end of input.
//! A harness that holds an exchange keeps its input open while it works, and
//! the run ends when it has answered everything said to it. A harness that
//! holds a thread keeps its process across turns, which [`thread`] drives.
mod fold;
mod input;
mod lines;
mod reaping;
mod receipts;
pub mod thread;

use super::{
	engine::stopping,
	error::Error,
	group::{self, Group, child_signals},
	harness::{Act, Asking, FailureKind, Harness, Invocation, Prepare, Signal, Stdin, Step},
	reply::MAX_PARTS,
};
pub use fold::Finish;
use fold::{Fold, decide, session_mismatch};
use input::{Input, Planned, WriteFailure, failed, next_said};
use lines::{LONG_LINE, Lines, Read};
use reaping::{Watched, reap};
use rooms_application::room::line::MAX_LINE_BYTES as MAX_REPLY_LINE_BYTES;
use std::{
	os::unix::{fs::symlink, process::CommandExt},
	path::Path,
	process::Stdio,
	time::Duration,
};
use tokio::{
	io::BufReader,
	process::{ChildStdin, ChildStdout, Command},
	signal::unix::Signal as ChildSignal,
	sync::{mpsc, oneshot, watch},
	time::{Instant, sleep_until, timeout},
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
/// How long a harness that has given its final answer may keep its output open
/// before its group is ended and the answer is taken, so a process it left
/// behind holding the pipe cannot hold the turn until the deadline.
const ANSWER_GRACE: Duration = Duration::from_secs(3);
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
	/// What the turn's asker says next, for a harness that holds an exchange.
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
	/// The transport write was confirmed and recorded in the originating turn.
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

	pub fn confirming_resume(mut self, required: bool) -> Self {
		self.confirm_resume = required;
		self
	}

	pub fn observing_session(mut self, opened: impl FnOnce(&str) -> Result<(), Error> + 'a) -> Self {
		self.session_opened = Some(Box::new(opened));
		self
	}
}

/// Where a run happens and where its group is recorded.
pub struct Place<'a> {
	pub workdir: &'a Path,
	pub groups: &'a Path,
	/// The record's file name in `groups`.
	pub record: &'a str,
}

enum Stop {
	Input(WriteFailure),
	Eof,
	/// The leader exited without an answer, and a process it left behind
	/// held its output open past [`EXIT_GRACE`].
	Exited,
	/// The harness gave its final answer and held its output open past
	/// [`ANSWER_GRACE`].
	Answered,
	Deadline,
	Shutdown,
	CalledOff,
	LostSession(String),
	SessionNotSaved(String),
}

/// Do the work an invocation asks for before its process starts.
fn prepare(steps: &[Prepare]) -> Result<(), String> {
	for step in steps {
		match step {
			Prepare::Dir(path) => std::fs::create_dir_all(path)
				.map_err(|error| format!("could not create {}: {error}", path.display()))?,
			Prepare::Link { target, at } => {
				if !target.exists() {
					return Err(format!("{} does not exist", target.display()));
				}
				if std::fs::read_link(at).is_ok_and(|current| current == *target) {
					continue;
				}
				match std::fs::remove_file(at) {
					Ok(()) => {}
					Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
					Err(error) => return Err(format!("could not replace {}: {error}", at.display())),
				}
				symlink(target, at).map_err(|error| format!("could not link {}: {error}", at.display()))?;
			}
			Prepare::File { at, contents } => {
				let (Some(directory), Some(name)) = (at.parent(), at.file_name().and_then(|name| name.to_str())) else {
					return Err(format!("{} is not a file path", at.display()));
				};
				rooms_platform::storage::atomic::replace_at(directory, name, [contents.as_bytes()]).map_err(
					|failure| {
						let (rooms_application::documents::WriteFailure::Unchanged(error)
						| rooms_application::documents::WriteFailure::Indeterminate(error)) = failure;
						format!("could not write {}: {error}", at.display())
					},
				)?;
			}
		}
	}
	Ok(())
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

/// A harness started in its own recorded group, with its stdout and its
/// stderr tail being read.
struct Launched {
	child_signal: ChildSignal,
	stdout: ChildStdout,
	/// The harness's input, when it stays open while the harness works.
	input: Option<Input>,
	watched: Watched,
}

/// Start the harness, or the finished [`Ran`] that says it could not start or
/// was never to. A failure to watch or record the group returns an error
/// before the harness receives its prompt.
fn launch(
	invocation: Invocation,
	said: mpsc::Receiver<String>,
	place: &Place<'_>,
	shutdown: &watch::Receiver<bool>,
) -> Result<Result<Launched, Ran>, Error> {
	let spawned = match spawn(invocation, place, shutdown, None, Planned::of)? {
		Ok(spawned) => spawned,
		Err(ran) => return Ok(Err(ran)),
	};
	let Spawned {
		child_signal,
		stdout,
		stdin,
		planned,
		watched,
	} = spawned;
	Ok(Ok(Launched {
		child_signal,
		stdout,
		input: planned.start(stdin, said),
		watched,
	}))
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
	group::require_vacant(place.groups, place.record)?;
	let planned = plan(invocation.stdin)?;
	if let Err(reason) = prepare(&invocation.prepare) {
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
	let group = Group::record(place.groups, place.record, leader)?;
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

/// Run the harness once. Each step the harness takes goes to `sink` as it is read, whole and
/// by value, before the run ends. The sink is synchronous and must not block.
///
/// A harness that holds an exchange is told what `told` says while it works,
/// and the run ends only when it has answered all of it. A run that ends
/// sooner, by its deadline or the harness's exit, has no answer. The runner
/// closes what is said the moment it will tell the harness nothing more, which
/// is at once for a harness that reads its prompt alone, so a sender learns
/// from its refusal that what it holds was not said. A turn called off ends
/// the run as the deadline does, whatever the harness reads.
pub async fn run(
	harness: &dyn Harness,
	mut invocation: Invocation,
	told: Told<'_>,
	place: &Place<'_>,
	deadline: Duration,
	shutdown: &mut watch::Receiver<bool>,
	sink: &mut dyn FnMut(Step),
) -> Result<Ran, Error> {
	let asked = invocation.resume.take();
	let Told {
		said,
		mut called_off,
		mut session_opened,
		confirm_resume,
		..
	} = told;
	let pin_opened_session = session_opened.is_some();
	let Launched {
		stdout,
		mut child_signal,
		mut input,
		mut watched,
	} = match launch(invocation, said, place, shutdown)? {
		Ok(launched) => launched,
		Err(ran) => return Ok(ran),
	};
	let mut fold = Fold::new(harness.text_is_delta());
	let mut input_failed = input.as_ref().map(Input::failures);
	let mut stdout = BufReader::new(stdout);
	let mut lines = Lines::default();
	let ends = Instant::now() + deadline;
	let mut grace: Option<Instant> = None;
	// When the leader exited, the output it left may still drain until then.
	let mut drained: Option<Instant> = None;
	let mut read_error = None;
	let stop = {
		let mut exit = std::pin::pin!(watched.group.exited(&mut child_signal));
		let mut observing_exit = true;
		let stop = 'running: loop {
			tokio::select! {
				biased;
				() = stopping(shutdown) => break Stop::Shutdown,
				() = stopping(&mut called_off) => break Stop::CalledOff,
				() = sleep_until(ends) => break Stop::Deadline,
				() = sleep_until(grace.unwrap_or(ends)), if grace.is_some() => break Stop::Answered,
				() = sleep_until(drained.unwrap_or(ends)), if drained.is_some() && grace.is_none() => break Stop::Exited,
				result = &mut exit, if observing_exit => {
					observing_exit = false;
					match result {
						Ok(()) => drained = Some(Instant::now() + EXIT_GRACE),
						Err(error) => fold.note(&format!("observing the harness's exit failed: {error}")),
					}
				}
				failure = failed(input_failed.as_mut()), if input.is_some() && drained.is_none() => break Stop::Input(failure),
				text = next_said(&mut input) => {
					if let Some(input) = &mut input {
						input.say(&text);
					}
				}
				read = lines.next(&mut stdout) => match read {
					// tolerant: an exchange harness's requests carry tool input,
					// which model output bounds below the line limit, and the end
					// of the run notes the skip.
					Ok(Read::Skipped(_)) => {}
					Ok(Read::Line(text)) => {
						let signals = match &mut input {
							Some(input) => input.read(harness, &text),
							None => harness.read(&text),
						};
						for signal in signals {
							if let Signal::Session(reported) = &signal {
								let expected = asked.as_deref().or({
									if pin_opened_session { fold.session.as_deref() } else { None }
								});
								if let Some(detail) = session_mismatch(expected, Some(reported)) {
									fold.apply(&signal);
									break 'running Stop::LostSession(detail);
								}
							}
							if confirm_resume && asked.is_some() && fold.session.is_none() {
								match &signal {
									Signal::Step(Step { act: Act::Raw { .. }, .. }) => continue,
									Signal::Step(_) | Signal::Final(_) => {
										break 'running Stop::LostSession(
											"the provider produced work before confirming the saved shared session".into(),
										);
									}
									_ => {}
								}
							}
							if let Err(error) = fold.observe(&signal, &mut session_opened) {
								break 'running Stop::SessionNotSaved(error.to_string());
							}
							if let Signal::Step(step) = signal {
								sink(step);
							}
						}
						if input.as_mut().is_some_and(Input::settled) {
							input = None;
						}
						if fold.answer.is_some() && input.is_none() && grace.is_none() {
							grace = Some(Instant::now() + ANSWER_GRACE);
						}
					}
					Ok(Read::End) => break Stop::Eof,
					Err(error) => {
						read_error = Some(format!("reading the harness's output failed: {error}"));
						break Stop::Eof;
					}
				},
			}
		};
		if matches!(stop, Stop::Eof)
			&& observing_exit
			&& let Ok(Err(error)) = timeout(EXIT_GRACE, exit).await
		{
			fold.note(&format!("observing the harness's exit failed: {error}"));
		}
		stop
	};
	// From here nothing more is said. A run that ends first leaves what it was
	// told unanswered, and the turn's next run is asked it again.
	if input.take().is_some_and(|input| input.owes()) {
		fold.cut_short();
	}
	let mut ran = conclude(
		harness,
		fold,
		Heardout {
			long_line: lines.skipped_any(),
			read_error,
		},
		stop,
		watched,
		asked,
	)
	.await;
	if session_opened.is_some() && matches!(&ran.finish, Finish::Answered(text) if !text.trim().is_empty()) {
		ran.finish = Finish::SessionNotSaved("the provider answered without naming its session".into());
	}
	Ok(ran)
}

/// How a harness's output ended, besides how the loop stopped.
struct Heardout {
	/// A line longer than the runner reads was skipped.
	long_line: bool,
	/// The read that failed, when one did.
	read_error: Option<String>,
}

/// End the harness's group, reap it, and decide how the invocation finished.
async fn conclude(
	harness: &dyn Harness,
	mut fold: Fold,
	heard_out: Heardout,
	stop: Stop,
	mut watched: Watched,
	asked: Option<String>,
) -> Ran {
	let Heardout { long_line, read_error } = heard_out;
	if long_line {
		fold.note(LONG_LINE);
	}
	if let Some(error) = &read_error {
		fold.note(error);
	}
	if let Stop::Input(failure) = &stop {
		fold.note(&failure.to_string());
	}
	let (code, tail) = reap(&mut watched, matches!(stop, Stop::Eof | Stop::Exited), &mut |note| {
		fold.note(note)
	})
	.await;
	let session = fold.session.clone();
	let notes = fold.notes.clone();
	let heard = if fold.engaged { Heard::Engaged } else { Heard::Silent };
	let finish = match stop {
		Stop::LostSession(detail) => Finish::LostSession(detail),
		Stop::SessionNotSaved(detail) => Finish::SessionNotSaved(detail),
		Stop::Shutdown => Finish::Cancelled,
		Stop::CalledOff => Finish::CalledOff,
		Stop::Deadline if fold.answer.is_none() => Finish::TimedOut,
		Stop::Deadline | Stop::Answered => decide(harness, fold, code, &tail, asked.as_deref()),
		Stop::Input(failure) => match decide(harness, fold, code, &tail, asked.as_deref()) {
			Finish::Failed(FailureKind::Crash, _) => Finish::Failed(FailureKind::Crash, failure.to_string()),
			finish => finish,
		},
		Stop::Eof | Stop::Exited => match decide(harness, fold, code, &tail, asked.as_deref()) {
			Finish::Failed(kind, detail) => match read_error {
				Some(error) => Finish::Failed(kind, format!("{detail} ({error})")),
				None => Finish::Failed(kind, detail),
			},
			finish => finish,
		},
	};
	Ran {
		finish,
		heard,
		session,
		notes,
	}
}

#[cfg(test)]
mod tests;
