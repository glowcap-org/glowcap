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
	AnswerDelivery, EXIT_GRACE, Finish, Heard, LONG_LINE, Lines, Place, Ran, Read, Replied, Spawned, Told, Watched,
	fold::{Fold, decide},
	input::{Ids, Writer, failed, writer},
	reap,
	receipts::Receipts,
	spawn,
};
use crate::bot::{
	engine::stopping,
	error::Error,
	harness::{Act, Asking, Choices, FailureKind, Invocation, QuestionStatus, Signal, Step, Thread},
	store::Log,
};
use answers::Answers;
use events::{Ended, Event, Events, Publisher};
use std::time::Duration;
use tokio::{
	io::BufReader,
	process::ChildStdout,
	signal::unix::Signal as ChildSignal,
	sync::{mpsc, oneshot, watch},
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
	/// Start the next turn with this prompt. The thread says whether it took
	/// it with [`Event::Begun`].
	Begin { prompt: String, separate_audience: bool },
	/// Tell the turn under way.
	Say(String),
	/// Stop the turn's work, or let the owner end an expired turn whose
	/// prompt is still waiting to be delivered.
	Cancel { only_waiting: bool },
	/// Settle the harness's request `key` with `answer`, or decline it.
	Answer(Replied, Option<oneshot::Sender<AnswerDelivery>>),
	/// Change one of the session's settings, and answer once the harness
	/// does, or at once when the session cannot take it.
	Set {
		set: rooms_application::agents::thread::Set,
		settled: oneshot::Sender<Result<(), Unset>>,
	},
	/// End the process now, without closing the session.
	End,
}

/// Only a command still in our hands is safe to offer to a new process.
/// Once dispatched, losing the provider's reply must never trigger a retry.
fn refuse_unread(command: Command) {
	if let Command::Set { set, settled } = command {
		// tolerant: a caller that stopped waiting needs no answer.
		let _ = settled.send(Err(Unset::Unsent(set)));
	}
}

async fn close_commands(mut commands: mpsc::UnboundedReceiver<Command>) {
	commands.close();
	while let Some(command) = commands.recv().await {
		refuse_unread(command);
	}
}

/// A turn's hold on a live thread. Dropping it closes the process.
pub struct Live {
	commands: mpsc::UnboundedSender<Command>,
	events: Events,
	reported: watch::Receiver<Reported>,
	task: JoinHandle<()>,
	/// Closes when the task holding the process ends, so a waiter learns the
	/// process is gone.
	ended: watch::Receiver<()>,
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
			ended,
		} = self;
		// The task closes once the commands end.
		drop((commands, events, reported, ended));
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
	confirm_session: bool,
	ids: Ids,
	stdout: ChildStdout,
	input: Writer,
	receipts: Option<Receipts>,
	child_signal: ChildSignal,
	watched: Watched,
	reported: watch::Sender<Reported>,
	/// How long the thread may wait for its next turn.
	idle: Duration,
	/// Dropped when the task ends, which closes every waiter's receiver.
	ended: watch::Sender<()>,
	/// Whose agent the process is, in the words of the line the log hears
	/// when it ends between turns, and the log.
	whose: String,
	log: Log,
	chosen: Choices,
}

fn write(input: Option<&Writer>, lines: Vec<String>) {
	if let Some(input) = input {
		input.write(lines);
	}
}

/// Write the thread's close lines, and close the input once the thread has
/// no answer to wait for.
fn closing(thread: &mut dyn Thread, input: &mut Option<Writer>) -> Phase {
	write(input.as_ref(), thread.close());
	if thread.settled() {
		*input = None;
	}
	Phase::Closing {
		until: Instant::now() + EXIT_GRACE,
	}
}

/// Decline each request in `signals`, which no turn hears, so the harness
/// does not wait on it. What declining reports of the thread is kept and the
/// rest dropped.
fn decline_unheard(thread: &mut dyn Thread, kept: &mut reported::Kept, input: Option<&Writer>, signals: Vec<Signal>) {
	for signal in signals {
		if let Signal::Step(step) = signal
			&& let Act::Ask { key, .. } = step.act
		{
			let out = thread.answer(&key, None);
			write(input, out.lines);
			// tolerant: no turn hears what the decline itself reports.
			drop(kept.keep(out.signals));
		}
	}
}

/// The task that holds one process until it ends.
async fn hold(held: Held, mut commands: mpsc::UnboundedReceiver<Command>, events: Publisher) {
	let Held {
		ended,
		mut thread,
		mut confirm_session,
		mut ids,
		stdout,
		input,
		receipts,
		mut child_signal,
		mut watched,
		reported,
		idle,
		whose,
		log,
		chosen,
	} = held;
	let mut input_failed = input.failures();
	let mut input = Some(input);
	let mut kept = reported::Kept::new(reported, chosen);
	// best-effort: a turn that left hears no event, and the bot hears the end
	// from the reaped group.
	let tell = async |event: Event| events.tell(event).await;
	let mut stdout = BufReader::new(stdout);
	let mut reading = Lines::default();
	let answers = Answers::new(receipts, ended.subscribe());
	let mut retiring = events.retirement();
	let mut phase = Phase::Turn;
	let mut taken: u64 = 0;
	let mut notes = Vec::new();
	let mut exit = Exit::Watching;
	let mut commands_open = true;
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
				() = async { let _ = retiring.wait_for(|retiring| *retiring).await; } => {
					notes.push("the provider did not confirm an answer before its connection ended".into());
					break false;
				}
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
				failure = failed(Some(&mut input_failed)), if drained.is_none() && !matches!(phase, Phase::Closing { .. }) => {
					notes.push(failure.to_string());
					break false;
				}
				command = commands.recv(), if commands_open => match command {
					None => {
						commands_open = false;
						if !matches!(phase, Phase::Closing { .. }) {
							phase = closing(&mut *thread, &mut input);
						}
					}
					Some(command) if matches!(phase, Phase::Closing { .. }) => refuse_unread(command),
					Some(Command::End) => break false,
					Some(Command::Begin { prompt, separate_audience }) => {
						let opens = matches!(phase, Phase::Between { .. })
							&& (!separate_audience || thread.separate_audience());
						let lines = opens.then(|| thread.next(&ids.mint(), &prompt)).flatten();
						if separate_audience && lines.is_some() {
							events.bound_turn();
						}
						tell(Event::Begun { taken: lines.is_some() }).await;
						if let Some(lines) = lines {
							write(input.as_ref(), lines);
							phase = Phase::Turn;
							taken = 0;
							if thread.waiting_for_agent() {
								tell(Event::Signals(vec![agent_availability(true)], None)).await;
							}
						}
					}
					Some(Command::Say(text)) if matches!(phase, Phase::Turn) => {
						write(input.as_ref(), thread.say(&ids.mint(), &text));
						taken += 1;
					}
					// A line said as the last turn settled starts the turn that
					// answers it.
					Some(Command::Say(text)) => match thread.next(&ids.mint(), &text) {
						Some(lines) => {
							write(input.as_ref(), lines);
							phase = Phase::Turn;
							taken += 1;
						}
						None => phase = closing(&mut *thread, &mut input),
					},
					Some(Command::Answer((key, answer), receipt)) => {
						if let (Phase::Turn, Some(input)) = (&phase, input.as_ref()) {
							let (out, provider) = thread.reported_answer(&key, answer);
							let signals = kept.keep(out.signals);
							answers.send(&events, input, out.lines, signals, receipt, provider).await;
						} else if let Some(receipt) = receipt {
							let _ = receipt.send(AnswerDelivery::Settled);
						}
					}
					Some(Command::Set { set, settled }) => {
						write(input.as_ref(), kept.set(&mut *thread, &set, settled));
					}
					Some(Command::Cancel { only_waiting }) => {
						if only_waiting && !thread.waiting_for_agent() {
							tell(Event::Uncancellable).await;
						} else if matches!(phase, Phase::Turn) {
							match thread.cancel() {
								Some(out) => {
									write(input.as_ref(), out.lines);
									let signals = kept.keep(out.signals);
									if !signals.is_empty() {
										tell(Event::Signals(signals, None)).await;
									}
								}
								None => tell(Event::Uncancellable).await,
							}
							if let Some((done, next)) = settle(&mut *thread, &mut input, idle, taken) {
								tell(done).await;
								phase = next;
							}
						}
					}
				},
				read = reading.next(&mut stdout) => {
					let waiting = thread.waiting_for_agent();
					let mut out = match read {
						Ok(Read::Line(text)) => thread.read(&text),
						Ok(Read::Skipped(skipped)) => thread.skipped(&skipped),
						Ok(Read::End) => break true,
						Err(error) => {
							notes.push(format!("reading the harness's output failed: {error}"));
							break false;
						}
					};
					let now_waiting = thread.waiting_for_agent();
					if waiting != now_waiting {
						out.signals.insert(0, agent_availability(now_waiting));
					}
					if confirm_session
						&& let Some(index) = out.signals.iter().position(|signal| matches!(signal, Signal::Session(_)))
						&& let Signal::Session(id) = out.signals.remove(index)
					{
						confirm_session = false;
						let (confirm, observed) = oneshot::channel();
						tell(Event::SessionOpened(id, confirm)).await;
						// Let the turn keep the session id before the provider
						// sees a prompt that follows the open reply.
						if observed.await.is_err() {
							break false;
						}
					}
					write(input.as_ref(), out.lines);
					// Between turns, only what the harness reports of its thread
					// counts, and a request no turn hears is declined.
					let signals = kept.keep(out.signals);
					match phase {
						Phase::Turn => {
							if !signals.is_empty() {
								tell(Event::Signals(signals, None)).await;
							}
							if let Some((done, next)) = settle(&mut *thread, &mut input, idle, taken) {
								tell(done).await;
								phase = next;
							}
						}
						Phase::Between { .. } => {
							decline_unheard(&mut *thread, &mut kept, input.as_ref(), signals);
							if !thread.ready() {
								phase = closing(&mut *thread, &mut input);
							}
						}
						Phase::Closing { .. } => {
							decline_unheard(&mut *thread, &mut kept, input.as_ref(), signals);
							if thread.settled() {
								input = None;
							}
						}
					}
				},
			}
		};
		close_commands(commands).await;
		if exited
			&& matches!(exit, Exit::Watching)
			&& let Ok(Err(error)) = timeout(EXIT_GRACE, exited_group).await
		{
			notes.push(format!("observing the harness's exit failed: {error}"));
		}
		exited
	};
	drop(input);
	if exited {
		let ending = thread.ended();
		for line in &ending.logged {
			log.line(line);
		}
		// tolerant: an ending holds only what the thread keeps, and no turn
		// hears the rest.
		drop(kept.keep(ending.signals));
	}
	if reading.skipped_any() {
		notes.push(LONG_LINE.into());
	}
	let (code, tail) = reap(&mut watched, &mut child_signal, exited, &mut |note| {
		notes.push(note.to_owned())
	})
	.await;
	if let Some(line) = ended_between_turns(&whose, &phase, exited, crate::bot::harness::adapter_exit(code, &tail)) {
		log.line(&line);
	}
	events.ended(Ended { code, tail, notes });
	drop(ended);
}

/// The line the bot logs of a process that ended by itself while it waited
/// for its next turn, where no turn hears the end, with the failure its exit
/// reports. A close the bot asked for logs nothing.
fn ended_between_turns(
	whose: &str,
	phase: &Phase,
	exited: bool,
	failure: Option<(FailureKind, String)>,
) -> Option<String> {
	(exited && matches!(phase, Phase::Between { .. })).then(|| {
		let how = failure.map_or_else(String::new, |(_, detail)| format!(": {detail}"));
		format!("the waiting agent of {whose} ended between turns{how}, so the next message starts it again")
	})
}

fn agent_availability(waiting: bool) -> Signal {
	Signal::Step(Step::of(Act::AgentAvailability { waiting }))
}

/// The phase after a turn that settled, which the turn hears with how many
/// lines the thread has `taken`, or none while it works. A thread ready for its next
/// turn waits for it at most `idle`.
fn settle(thread: &mut dyn Thread, input: &mut Option<Writer>, idle: Duration, taken: u64) -> Option<(Event, Phase)> {
	if !thread.settled() {
		return None;
	}
	let ready = thread.ready();
	Some((
		Event::Settled { ready, taken },
		if ready {
			Phase::Between {
				until: Instant::now() + idle,
			}
		} else {
			closing(thread, input)
		},
	))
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
		let fold = Fold::new();
		turn::turn(self.live, fold, self.asked, hearing).await
	}
}

/// Start a harness that holds a thread and give it its first turn's prompt,
/// or say how the run ended when the harness never started. Between turns the
/// thread waits at most `idle` before its process closes.
pub fn open(
	invocation: Invocation,
	idle: Duration,
	place: &Place<'_>,
	shutdown: &mut watch::Receiver<bool>,
) -> Result<Result<Opened, Ran>, Error> {
	open_for_turn(invocation, idle, place, shutdown, false)
}

/// A new shared session lets its caller observe the session id before the
/// runner writes any lines that follow the provider's open reply.
pub fn open_for_turn(
	mut invocation: Invocation,
	idle: Duration,
	place: &Place<'_>,
	shutdown: &mut watch::Receiver<bool>,
	shared: bool,
) -> Result<Result<Opened, Ran>, Error> {
	let asked = invocation.resume.take();
	let confirm_session = shared && asked.is_none();
	let receipts = invocation.thread.provider_answer_receipts().then(Receipts::new);
	let Spawned {
		child_signal,
		stdout,
		stdin,
		prompt,
		mut thread,
		mut ids,
		watched,
	} = match spawn(invocation, place, shutdown, receipts.clone())? {
		Ok(spawned) => spawned,
		Err(ran) => return Ok(Err(ran)),
	};
	let input = writer(stdin);
	write(Some(&input), thread.open(&ids.mint(), &prompt));
	let (commands, commanded) = mpsc::unbounded_channel();
	let (told_turn, events) = Publisher::channel();
	if shared {
		told_turn.bound_turn();
	}
	let (reports, reported) = watch::channel(Reported::default());
	let (ended_tx, ended) = watch::channel(());
	let held = Held {
		thread,
		confirm_session,
		ids,
		stdout,
		input,
		receipts,
		child_signal,
		watched,
		reported: reports,
		idle,
		ended: ended_tx,
		whose: place.whose.to_string(),
		log: place.log.clone(),
		chosen: place.chosen.clone(),
	};
	let live = Live {
		commands,
		events,
		reported,
		task: tokio::spawn(hold(held, commanded, told_turn)),
		ended,
	};
	Ok(Ok(Opened { live, asked }))
}

mod answers;
mod events;
mod parked;
mod reported;
mod turn;
mod waiting;
pub use parked::{Parked, ResumeFailure, Threads, Unkept, vacated};
pub use reported::{Reported, Unset, Watch};
pub use turn::{Hearing, Untaken, take};

#[cfg(test)]
mod tests;
