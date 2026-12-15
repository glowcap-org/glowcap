//! The run of a harness that holds no thread: it reads its prompt, then the
//! end of input, and answers once. Only the stand-in of the process tests
//! runs this way. Every agent holds a thread, which [`super::thread`] drives.
use super::{
	fold::{Fold, decide, session_mismatch},
	*,
};
use crate::bot::{
	engine::stopping,
	harness::{Act, Harness, Signal, Step},
};
use tokio::{
	io::{AsyncWriteExt, BufReader},
	time::{Instant, sleep_until, timeout},
};

/// How long a harness that has given its final answer may keep its output open
/// before its group is ended and the answer is taken, so a process it left
/// behind holding the pipe cannot hold the turn until the deadline.
const ANSWER_GRACE: Duration = Duration::from_secs(3);
/// A harness's input with everything that can fail done, so that a harness
/// that started is always given its prompt.
struct Planned(String);

impl Planned {
	fn of(stdin: Stdin) -> Result<Self, Error> {
		match stdin {
			Stdin::Prompt(prompt) => Ok(Self(prompt)),
			Stdin::Thread { .. } => Err(Error::Usage(
				"a harness that holds a thread runs through its thread".into(),
			)),
		}
	}

	/// Give the harness its prompt on `stdin`, then the end of input.
	fn start(self, mut stdin: ChildStdin) {
		tokio::spawn(async move {
			// best-effort: a harness that exits before reading its prompt reports
			// that through its exit status, which the turn already classifies.
			let _ = stdin.write_all(self.0.as_bytes()).await;
		});
	}
}

enum Stop {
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

/// A harness started in its own recorded group, with its stdout and its
/// stderr tail being read.
pub(super) struct Launched {
	pub(super) child_signal: ChildSignal,
	pub(super) stdout: ChildStdout,
	pub(super) watched: Watched,
}

/// Start the harness, or the finished [`Ran`] that says it could not start or
/// was never to. A failure to watch or record the group returns an error
/// before the harness receives its prompt.
pub(super) fn launch(
	invocation: Invocation,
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
	planned.start(stdin);
	Ok(Ok(Launched {
		child_signal,
		stdout,
		watched,
	}))
}

/// Run the harness once. Each step the harness takes goes to `sink` as it is read, whole and
/// by value, before the run ends. The sink is synchronous and must not block.
///
/// The harness reads its prompt alone, so the runner closes what is said at
/// once, and a sender learns from its refusal that what it holds was not
/// said. A turn called off ends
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
	// Nothing more reaches a harness that reads its prompt alone.
	drop(said);
	let pin_opened_session = session_opened.is_some();
	let Launched {
		stdout,
		mut child_signal,
		mut watched,
	} = match launch(invocation, place, shutdown)? {
		Ok(launched) => launched,
		Err(ran) => return Ok(ran),
	};
	let mut fold = Fold::new(harness.text_is_delta());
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
				read = lines.next(&mut stdout) => match read {
					// tolerant: the end of the run notes the skipped line.
					Ok(Read::Skipped(_)) => {}
					Ok(Read::Line(text)) => {
						for signal in harness.read(&text) {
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
						if fold.answer.is_some() && grace.is_none() {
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
