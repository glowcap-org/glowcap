//! A harness process held across a conversation's turns. A task per process
//! owns its [`Thread`], reads every line the process writes, and writes what
//! the thread answers. A turn talks to that task through a [`Live`] handle:
//! it begins, tells the harness what is said, cancels, and hears the turn's
//! signals until the thread settles. Between turns the task keeps reading, so
//! the thread's state stays current and the process never blocks on a full
//! pipe, and it ends the process once the thread has been idle for the
//! bound its opener sets, [`THREAD_IDLE`] for the bot's own turns.
//!
//! The process ends by closing: the thread's close lines, then the end of
//! input, then [`EXIT_GRACE`] for the process to exit, then the end of its
//! group. It closes when the bot drops its handle, when the thread can take
//! no next turn, when it has been idle too long, and when [`Threads`] holds
//! more than [`MAX_LIVE_THREADS`]. It ends at once, without closing, when a
//! turn cannot stop it any other way.
use super::{
	EXIT_GRACE, Finish, Heard, LONG_LINE, Lines, Place, Ran, Replied, Spawned, Told, Watched,
	fold::{Fold, decide},
	input::{Ids, writer},
	reap, spawn,
};
use crate::bot::{
	engine::stopping,
	error::Error,
	harness::{Act, Harness, Invocation, Signal, Stdin, Step, Thread},
};
use std::time::Duration;
use tokio::{
	io::BufReader,
	process::ChildStdout,
	signal::unix::Signal as ChildSignal,
	sync::{broadcast::error::RecvError, mpsc, oneshot, watch},
	task::JoinHandle,
	time::{Instant, sleep_until, timeout},
};

/// How long a thread may wait for its next turn before its process closes.
pub const THREAD_IDLE: Duration = Duration::from_secs(10 * 60);
/// The most processes [`Threads`] keeps between turns. Past it, the one
/// whose turn ended longest ago closes.
pub const MAX_LIVE_THREADS: usize = 4;
/// How long a called-off or halted turn waits for the harness to stop its
/// work before its process ends.
const CANCEL_GRACE: Duration = Duration::from_secs(5);
/// How long a request a reader of the bot's turn can answer waits before it
/// is declined. The turn's own deadline bounds it too.
pub const REQUEST_WAIT: Duration = Duration::from_secs(300);

/// What a turn asks of the task that holds a thread.
enum Command {
	/// Start the next turn with this prompt. `begun` says whether the thread
	/// took it.
	Begin {
		prompt: String,
		begun: oneshot::Sender<bool>,
	},
	/// Tell the turn under way.
	Say(String),
	/// Stop the turn's work.
	Cancel,
	/// Settle the harness's request `key` with `answer`, or decline it.
	Answer(Replied),
	/// Change one of the session's settings, and answer once the harness
	/// does, or at once when the session cannot take it.
	Set {
		set: rooms_application::agents::thread::Set,
		settled: oneshot::Sender<Result<(), Unset>>,
	},
	/// End the process now, without closing the session.
	End,
}

/// What the task that holds a thread tells the turn under way.
enum Event {
	Signals(Vec<Signal>),
	/// The turn settled. A thread that is not `ready` is closing.
	Settled {
		ready: bool,
	},
	/// The thread has no session to cancel in.
	Uncancellable,
	/// The process ended and its group was reaped.
	Ended(Ended),
}

/// How a held process ended.
struct Ended {
	code: Option<i32>,
	tail: String,
	notes: Vec<String>,
}

/// A turn's hold on a live thread. Dropping it closes the process.
pub struct Live {
	commands: mpsc::UnboundedSender<Command>,
	events: mpsc::UnboundedReceiver<Event>,
	reported: watch::Receiver<Reported>,
	task: JoinHandle<()>,
}

impl Live {
	fn send(&self, command: Command) {
		// best-effort: a task that ended sent its end as an event, which the
		// turn reads next.
		let _ = self.commands.send(command);
	}

	/// Close the process and wait until its group is reaped.
	pub async fn close(self) {
		let Self {
			commands,
			events,
			reported,
			task,
		} = self;
		// The task closes once the commands end.
		drop((commands, events, reported));
		// tolerant: a task that panicked dropped its process, which ended its group.
		let _ = task.await;
	}

	/// End the process without closing its session, and wait until its group
	/// is reaped.
	async fn end(self) {
		self.send(Command::End);
		self.close().await;
	}

	/// Let the process close on its own, and hand back what finishes once its
	/// group is reaped.
	fn release(self) -> JoinHandle<()> {
		self.task
	}
}

/// What the task knows of the process's exit.
enum Exit {
	/// It is watched for.
	Watching,
	/// The leader exited, and what it wrote may drain until `until`.
	Draining { until: Instant },
	/// Watching for it failed, so the output's end or a deadline ends the
	/// task.
	Unwatched,
}

/// The lifecycle of a held process.
enum Phase {
	/// A turn is under way, and what the thread reads goes to it.
	Turn,
	/// The thread is ready for its next turn until `until`.
	Between { until: Instant },
	/// The session is closing, and the process has until `until` to exit.
	Closing { until: Instant },
}

/// The process a turn started and everything the task holding it owns.
struct Held {
	thread: Box<dyn Thread>,
	ids: Ids,
	stdout: ChildStdout,
	input: mpsc::UnboundedSender<String>,
	child_signal: ChildSignal,
	watched: Watched,
	reported: watch::Sender<Reported>,
	/// How long the thread may wait for its next turn.
	idle: Duration,
}

fn write(input: Option<&mpsc::UnboundedSender<String>>, lines: Vec<String>) {
	if let Some(input) = input {
		for line in lines {
			// best-effort: a process that stopped reading ends, which the task
			// reads next.
			let _ = input.send(line);
		}
	}
}

/// Write the thread's close lines, and close the input once the thread has
/// no answer to wait for.
fn closing(thread: &mut dyn Thread, input: &mut Option<mpsc::UnboundedSender<String>>) -> Phase {
	write(input.as_ref(), thread.close());
	if thread.settled() {
		*input = None;
	}
	Phase::Closing {
		until: Instant::now() + EXIT_GRACE,
	}
}

/// The task that holds one process until it ends.
async fn hold(held: Held, mut commands: mpsc::UnboundedReceiver<Command>, events: mpsc::UnboundedSender<Event>) {
	let Held {
		mut thread,
		mut ids,
		stdout,
		input,
		mut child_signal,
		mut watched,
		reported,
		idle,
	} = held;
	let mut input = Some(input);
	let mut kept = reported::Kept::new(reported);
	// best-effort: a turn that left hears no event, and the bot hears the end
	// from the reaped group.
	let tell = |event: Event| {
		let _ = events.send(event);
	};
	let mut stdout = BufReader::new(stdout);
	let mut reading = Lines::default();
	let mut phase = Phase::Turn;
	let mut notes = Vec::new();
	let mut exit = Exit::Watching;
	let exited = {
		let mut exited_group = std::pin::pin!(watched.group.exited(&mut child_signal));
		let exited = loop {
			let wake = match phase {
				Phase::Turn => None,
				Phase::Between { until } | Phase::Closing { until } => Some(until),
			};
			let drained = match exit {
				Exit::Draining { until } => Some(until),
				Exit::Watching | Exit::Unwatched => None,
			};
			tokio::select! {
				biased;
				() = sleep_until(drained.unwrap_or_else(Instant::now)), if drained.is_some() => break true,
				() = sleep_until(wake.unwrap_or_else(Instant::now)), if wake.is_some() => match phase {
					Phase::Closing { .. } => break false,
					Phase::Turn | Phase::Between { .. } => phase = closing(&mut *thread, &mut input),
				},
				result = &mut exited_group, if matches!(exit, Exit::Watching) => {
					exit = match result {
						Ok(()) => Exit::Draining { until: Instant::now() + EXIT_GRACE },
						Err(error) => {
							notes.push(format!("observing the harness's exit failed: {error}"));
							Exit::Unwatched
						}
					};
				}
				command = commands.recv(), if !matches!(phase, Phase::Closing { .. }) => match command {
					None => phase = closing(&mut *thread, &mut input),
					Some(Command::End) => break false,
					Some(Command::Begin { prompt, begun }) => {
						let lines = match phase {
							Phase::Between { .. } => thread.next(&ids.mint(), &prompt),
							Phase::Turn | Phase::Closing { .. } => None,
						};
						// best-effort: a turn that stopped waiting takes no answer.
						let _ = begun.send(lines.is_some());
						if let Some(lines) = lines {
							write(input.as_ref(), lines);
							phase = Phase::Turn;
						}
					}
					Some(Command::Say(text)) => {
						if matches!(phase, Phase::Turn) {
							write(input.as_ref(), thread.say(&ids.mint(), &text));
						}
					}
					Some(Command::Answer((key, answer))) => {
						if matches!(phase, Phase::Turn) {
							let out = thread.answer(&key, answer);
							write(input.as_ref(), out.lines);
							let signals = kept.keep(out.signals);
							if !signals.is_empty() {
								tell(Event::Signals(signals));
							}
						}
					}
					Some(Command::Set { set, settled }) => {
						write(input.as_ref(), kept.ask(thread.set(&set), settled).into_iter().collect());
					}
					Some(Command::Cancel) => {
						if matches!(phase, Phase::Turn) {
							match thread.cancel() {
								Some(out) => {
									write(input.as_ref(), out.lines);
									let signals = kept.keep(out.signals);
									if !signals.is_empty() {
										tell(Event::Signals(signals));
									}
								}
								None => tell(Event::Uncancellable),
							}
							if let Some(next) = settle(&mut *thread, &mut input, idle, &tell) {
								phase = next;
							}
						}
					}
				},
				read = reading.next(&mut stdout) => match read {
					Ok(Some(text)) => {
						let out = thread.read(&text);
						write(input.as_ref(), out.lines);
						// Between turns, only what the harness reports of its thread counts.
						let signals = kept.keep(out.signals);
						match phase {
							Phase::Turn => {
								if !signals.is_empty() {
									tell(Event::Signals(signals));
								}
								if let Some(next) = settle(&mut *thread, &mut input, idle, &tell) {
									phase = next;
								}
							}
							Phase::Between { .. } if !thread.ready() => phase = closing(&mut *thread, &mut input),
							Phase::Between { .. } => {}
							Phase::Closing { .. } => {
								if thread.settled() {
									input = None;
								}
							}
						}
					}
					Ok(None) => break true,
					Err(error) => {
						notes.push(format!("reading the harness's output failed: {error}"));
						break false;
					}
				},
			}
		};
		if exited
			&& matches!(exit, Exit::Watching)
			&& let Ok(Err(error)) = timeout(EXIT_GRACE, exited_group).await
		{
			notes.push(format!("observing the harness's exit failed: {error}"));
		}
		exited
	};
	drop(input);
	if reading.skipped > 0 || reading.skipping {
		notes.push(LONG_LINE.into());
	}
	let (code, tail) = reap(&mut watched, exited, &mut |note| notes.push(note.to_owned())).await;
	tell(Event::Ended(Ended { code, tail, notes }));
}

/// The phase after a turn that settled, which the turn hears, or none while
/// it works. A thread ready for its next turn waits for it at most `idle`.
fn settle(
	thread: &mut dyn Thread,
	input: &mut Option<mpsc::UnboundedSender<String>>,
	idle: Duration,
	tell: &dyn Fn(Event),
) -> Option<Phase> {
	if !thread.settled() {
		return None;
	}
	let ready = thread.ready();
	tell(Event::Settled { ready });
	Some(if ready {
		Phase::Between {
			until: Instant::now() + idle,
		}
	} else {
		closing(thread, input)
	})
}

/// How a turn on a thread stopped.
enum Stop {
	Settled { ready: bool },
	Ended(Ended),
	Shutdown,
	CalledOff,
	Deadline,
}

/// What one turn on a thread hears from outside and where its steps go, as
/// [`super::run`] takes them.
pub struct Hearing<'a> {
	pub harness: &'a dyn Harness,
	pub told: Told,
	pub deadline: Duration,
	pub shutdown: &'a mut watch::Receiver<bool>,
	pub sink: &'a mut dyn FnMut(Step),
}

/// A harness that holds a thread, started and not yet through its first
/// turn.
pub struct Opened {
	live: Live,
	/// The session its process was asked to resume.
	asked: Option<String>,
}

impl Opened {
	pub fn watch(&self) -> Watch {
		self.live.watch()
	}

	/// The thread as it stands, which no turn has run on. The caller parks
	/// it, or lets it close.
	pub fn into_live(self) -> Live {
		self.live
	}

	/// Run the first turn, as [`super::run`] does. The thread is handed back
	/// when it can take the conversation's next turn.
	pub async fn first(self, hearing: Hearing<'_>) -> (Ran, Option<Live>) {
		let fold = Fold::new(hearing.harness.text_is_delta());
		turn(self.live, fold, self.asked, hearing).await
	}
}

/// Start a harness that holds a thread and give it its first turn's prompt,
/// or say how the run ended when the harness never started. Between turns the
/// thread waits at most `idle` before its process closes.
pub fn open(
	mut invocation: Invocation,
	idle: Duration,
	place: &Place<'_>,
	shutdown: &mut watch::Receiver<bool>,
) -> Result<Result<Opened, Ran>, Error> {
	let asked = invocation.resume.take();
	let plan = |stdin| match stdin {
		Stdin::Thread { prompt, thread } => Ok((prompt, thread, Ids::new()?)),
		Stdin::Prompt(_) | Stdin::Exchange { .. } => Err(Error::Usage("this harness holds no thread".into())),
	};
	let Spawned {
		child_signal,
		stdout,
		stdin,
		planned: (prompt, mut thread, mut ids),
		watched,
	} = match spawn(invocation, place, shutdown, plan)? {
		Ok(spawned) => spawned,
		Err(ran) => return Ok(Err(ran)),
	};
	let input = writer(stdin);
	write(Some(&input), thread.open(&ids.mint(), &prompt));
	let (commands, commanded) = mpsc::unbounded_channel();
	let (told_turn, events) = mpsc::unbounded_channel();
	let (reports, reported) = watch::channel(Reported::default());
	let held = Held {
		thread,
		ids,
		stdout,
		input,
		child_signal,
		watched,
		reported: reports,
		idle,
	};
	let live = Live {
		commands,
		events,
		reported,
		task: tokio::spawn(hold(held, commanded, told_turn)),
	};
	Ok(Ok(Opened { live, asked }))
}

/// Run the conversation's next turn on a thread that ran its last. None means
/// the thread could not take it and its process has ended, so the turn starts
/// a new one.
pub async fn resume(live: Live, prompt: String, hearing: Hearing<'_>) -> Option<(Ran, Option<Live>)> {
	if *hearing.shutdown.borrow() {
		let ran = Ran {
			finish: Finish::Cancelled,
			heard: Heard::NeverRan,
			session: None,
			notes: Vec::new(),
		};
		return Some((ran, Some(live)));
	}
	let (begun, taken) = oneshot::channel();
	live.send(Command::Begin { prompt, begun });
	if !taken.await.unwrap_or(false) {
		live.close().await;
		return None;
	}
	// The thread's session already holds the conversation, so a failure of
	// this turn never proves it unusable.
	let mut fold = Fold::new(hearing.harness.text_is_delta());
	fold.engaged = true;
	Some(turn(live, fold, None, hearing).await)
}

/// Hear one turn on a live thread to its end, and hand the thread back when
/// it can take the next. `asked` is the session the turn's process was asked
/// to resume.
async fn turn(mut live: Live, mut fold: Fold, asked: Option<String>, hearing: Hearing<'_>) -> (Ran, Option<Live>) {
	let Hearing {
		harness,
		told,
		deadline,
		shutdown,
		sink,
	} = hearing;
	let Told {
		mut said,
		mut called_off,
		mut replied,
		answering,
		wait,
	} = told;
	let ends = Instant::now() + deadline;
	let mut listening = true;
	let mut replying = true;
	// The requests a reader can answer, each with when its wait ends.
	let mut waiting: Vec<(String, Instant)> = Vec::new();
	let stop = loop {
		let wait_ends = waiting.iter().map(|(_, until)| *until).min();
		tokio::select! {
			biased;
			() = stopping(shutdown) => break Stop::Shutdown,
			() = stopping(&mut called_off) => break Stop::CalledOff,
			() = sleep_until(ends) => break Stop::Deadline,
			() = sleep_until(wait_ends.unwrap_or(ends)), if wait_ends.is_some() => {
				let now = Instant::now();
				for (key, _) in waiting.extract_if(.., |(_, until)| *until <= now) {
					live.send(Command::Answer((key, None)));
				}
			}
			text = said.recv(), if listening => match text {
				Some(text) => live.send(Command::Say(text)),
				None => listening = false,
			},
			reply = replied.recv(), if replying => match reply {
				Ok((key, answer)) => {
					if let Some(place) = waiting.iter().position(|(waits, _)| *waits == key) {
						waiting.remove(place);
						live.send(Command::Answer((key, answer)));
					}
				}
				// tolerant: an answer the run fell behind on leaves its
				// request to be declined when its wait ends.
				Err(RecvError::Lagged(_)) => {}
				Err(RecvError::Closed) => replying = false,
			},
			event = live.events.recv() => match event {
				Some(Event::Signals(signals)) => {
					for signal in signals {
						fold.apply(&signal);
						if let Signal::Step(step) = signal {
							match &step.act {
								Act::Ask { key, ask } if answering.waits(ask.asking) => {
									waiting.push((key.clone(), Instant::now() + wait));
								}
								Act::Ask { key, .. } => live.send(Command::Answer((key.clone(), None))),
								Act::Settled { key, .. } => waiting.retain(|(waits, _)| waits != key),
								_ => {}
							}
							sink(step);
						}
					}
				}
				Some(Event::Settled { ready }) => break Stop::Settled { ready },
				Some(Event::Uncancellable) => {}
				Some(Event::Ended(ended)) => break Stop::Ended(ended),
				None => break Stop::Ended(Ended {
					code: None,
					tail: String::new(),
					notes: vec!["the task holding the harness ended without a word".into()],
				}),
			},
		}
	};
	// From here nothing more is said, and a sender learns that from its refusal.
	drop(said);
	if let Stop::Ended(ended) = &stop {
		// The process ended with the turn unsettled, so what it said was
		// never answered whole.
		fold.cut_short();
		for note in &ended.notes {
			fold.note(note);
		}
	}
	let heard = if fold.engaged { Heard::Engaged } else { Heard::Silent };
	let session = fold.session.clone();
	let notes = fold.notes.clone();
	let asked = asked.as_deref();
	let (finish, kept) = match stop {
		// A halt ends the turn's thinking, so the agent stops its work too
		// and takes the turn again from the start once the access returns.
		Stop::Shutdown => (Finish::Cancelled, cancelled(live).await),
		Stop::CalledOff => (Finish::CalledOff, cancelled(live).await),
		Stop::Deadline => {
			live.end().await;
			let finish = match fold.answer {
				Some(_) => decide(harness, fold, None, "", asked),
				None => Finish::TimedOut,
			};
			(finish, None)
		}
		Stop::Settled { ready } => {
			// A settled turn said everything in its signals, so it reads as an
			// exit with nothing more to say.
			let finish = decide(harness, fold, Some(0), "", asked);
			if ready {
				(finish, Some(live))
			} else {
				live.close().await;
				(finish, None)
			}
		}
		Stop::Ended(ended) => {
			live.close().await;
			(decide(harness, fold, ended.code, &ended.tail, asked), None)
		}
	};
	let ran = Ran {
		finish,
		heard,
		session,
		notes,
	};
	(ran, kept)
}

/// Cancel the work of a turn called off or halted, and hand the thread back
/// when the harness stopped within [`CANCEL_GRACE`] and can take the next
/// turn. Otherwise the process ends.
async fn cancelled(mut live: Live) -> Option<Live> {
	live.send(Command::Cancel);
	let stopped = timeout(CANCEL_GRACE, async {
		loop {
			match live.events.recv().await {
				Some(Event::Signals(_)) => {}
				Some(Event::Settled { ready }) => return ready,
				Some(Event::Uncancellable | Event::Ended(_)) | None => return false,
			}
		}
	})
	.await
	.unwrap_or(false);
	if stopped {
		return Some(live);
	}
	live.end().await;
	None
}

mod parked;
mod reported;
pub use parked::{Parked, Threads};
pub use reported::{Reported, Unset, Watch};

#[cfg(test)]
mod tests;
