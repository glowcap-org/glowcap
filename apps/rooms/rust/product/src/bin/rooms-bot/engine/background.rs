//! Running the background commands turns ask for. The bot starts each one
//! the table shows as asked, hosts a terminal for it under the asking turn's
//! transcript or on a line of its own, and writes what the command prints to
//! both the terminal and the file its agent reads.
//!
//! A command lasts as serving does: this worker owns every process, and
//! dropping it ends them. Each command reads and sends on its own, so a
//! slow session slows that command's output and nothing else. A terminal
//! whose session call fails stops following its command, and the command
//! goes on, readable and stoppable by its agent. When the command ends, its
//! terminal ends too, or is withdrawn when it cannot take its end, so no
//! reader holds a command as running after it stopped.
//!
//! Output goes out at most once in [`PACE`], each write at most
//! [`MAX_WRITE_BYTES`], and a command that prints faster waits on its own
//! writes as it would on a slow terminal.
//!
//! A reader who may stop the command may also type into it, through the same
//! control, and [`input`] bounds what waits for the command to read it.
use super::{
	Env,
	deliver::within,
	feed::{HOSTING_DEADLINE, shown},
};
use crate::bot::{
	background::{
		self, End, Reason, Row, State, Tail,
		process::{Output, Process},
	},
	fault, identity,
	ledger::TurnId,
	record::{OPERATE, Record},
	reminders::now,
	rooms::Spot,
	rooms::{Called, ConversationId, Does, Handle, LineLinks, Outcome, Outgoing, Rooms, SEND_DEADLINE},
	store::Store,
};
use futures_util::{StreamExt, stream::FuturesUnordered};
use input::Typed;
use rooms_application::{
	live::{
		Control, Held,
		terminal::{self, Change, MAX_WRITE_BYTES, Size, Status, Terminal},
	},
	word::Word,
};
use std::{cell::RefCell, convert::Infallible, rc::Rc, time::Duration};
use tokio::{
	sync::Notify,
	time::{Instant, MissedTickBehavior, interval, sleep, sleep_until, timeout},
};

/// How often the worker looks for a turn's edit of the table.
const TICK: Duration = Duration::from_millis(500);
/// The least time between two writes of one command's output.
const PACE: Duration = Duration::from_millis(50);
/// How long after a command prints its latest output is saved for its
/// agent, so a command that prints without pause saves once in this long.
const SAVE_AFTER: Duration = Duration::from_secs(1);
/// How long an exited command's last output is read for, and how many
/// writes of it are taken.
const LAST_WORDS: Duration = Duration::from_millis(250);
const LAST_WRITES: usize = 16;
/// How long the worker waits to write a command's end again after the
/// table refused it.
const RECORD_AGAIN: Duration = Duration::from_secs(1);

/// The number a terminal's control goes by. A terminal holds one control,
/// so the number alone names it.
const CONTROL: Held = Held(1);

/// The commands this serving bot is starting or runs. A command is here from
/// before its row says it runs, so a stop that follows the row finds it.
#[derive(Default)]
pub struct Started(RefCell<Vec<One>>);

struct One {
	number: u64,
	/// The turn that asked for the command.
	turn: TurnId,
	/// The terminal the command is shown as, once it is hosted.
	handle: Option<Handle>,
	/// Told once to end the command. A command still starting ends as soon
	/// as it has started.
	stop: Rc<Notify>,
	/// Where what a reader types waits for the command's terminal. It stays
	/// here until the command's follow has returned, so a call refused once
	/// the follow closes its end says why.
	keys: input::Keys,
}

impl Started {
	/// What a reader's call does to the command whose terminal it names, or
	/// nothing when it names no running command's terminal. `refusal`
	/// refuses a call a terminal's control does not take.
	pub fn take(&self, called: &Called, refusal: &'static str) -> Option<Result<(), &'static str>> {
		let started = self.0.borrow();
		let one = started.iter().find(|one| one.handle == Some(called.handle))?;
		let call = &called.call;
		Some(match call.verb.as_str() {
			_ if call.control != CONTROL => Err(refusal),
			terminal::STOP if call.body.is_empty() => {
				one.stop.notify_one();
				Ok(())
			}
			terminal::INPUT if !call.body.is_empty() => one.keys.send(&call.body),
			_ => Err(refusal),
		})
	}

	fn stop(&self, number: u64) {
		if let Some(one) = self.0.borrow().iter().find(|one| one.number == number) {
			one.stop.notify_one();
		}
	}

	/// Whether a command turn `turn` asked for is starting or runs.
	pub fn runs_for(&self, turn: TurnId) -> bool {
		self.0.borrow().iter().any(|one| one.turn == turn)
	}

	/// Hold command `number`, which turn `turn` asked for, from before it
	/// starts, and give what tells it to stop and the queue of what is typed
	/// into it.
	fn starting(&self, number: u64, turn: TurnId) -> (Rc<Notify>, input::Queue) {
		let stop = Rc::new(Notify::new());
		let (keys, queue) = input::queue();
		self.0.borrow_mut().push(One {
			number,
			turn,
			handle: None,
			stop: stop.clone(),
			keys,
		});
		(stop, queue)
	}

	fn shown(&self, number: u64, handle: Handle) {
		if let Some(one) = self.0.borrow_mut().iter_mut().find(|one| one.number == number) {
			one.handle = Some(handle);
		}
	}

	fn ended(&self, number: u64) {
		self.0.borrow_mut().retain(|one| one.number != number);
	}
}

/// Run every command the table asks for, until dropped.
pub async fn run<R: Rooms>(env: &Env<'_, R>) -> Infallible {
	let root = env.store.root();
	if let Err(error) = background::recover(root, now()) {
		env.store
			.log(&format!("ending the background commands of an earlier start: {error}"));
	}
	let mut running = FuturesUnordered::new();
	// Rows take rising numbers, so every row below this one was seen.
	let mut unseen = 0;
	let mut last = None;
	let mut failing = false;
	let mut tick = interval(TICK);
	tick.set_missed_tick_behavior(MissedTickBehavior::Skip);
	loop {
		tokio::select! {
			_ = tick.tick() => {}
			Some(()) = running.next(), if !running.is_empty() => continue,
		}
		// A verb runs in another process, and its edit replaces the file.
		// An idle tick reads the file's name alone.
		let rows = background::mark(root).and_then(|mark| {
			if mark.is_none() || mark == last {
				return Ok(Vec::new());
			}
			let rows = background::rows(root)?;
			last = mark;
			Ok(rows)
		});
		let rows = match rows {
			Ok(rows) => {
				failing = false;
				rows
			}
			Err(error) => {
				if !std::mem::replace(&mut failing, true) {
					env.store.log(&format!("reading the background commands: {error}"));
				}
				continue;
			}
		};
		for row in rows {
			match row.state {
				State::Asked if row.number >= unseen => {
					unseen = row.number + 1;
					running.push(command(env, row));
				}
				State::Running { stop: true } => env.background.stop(row.number),
				_ => {}
			}
		}
	}
}

/// Run one command from its start to its end, and record how it ended.
async fn command<R: Rooms>(env: &Env<'_, R>, row: Row) {
	let root = env.store.root();
	let (stop, queue) = env.background.starting(row.number, row.turn);
	let how = match start(env, &row, stop, queue).await {
		Ok(Some(shown)) => Some(shown.follow().await),
		// Its agent stopped it before it started, and the row says so.
		Ok(None) => None,
		Err(reason) => Some(End::Failed(Reason::cut(reason))),
	};
	env.background.ended(row.number);
	super::feed::after_command(env, row.turn).await;
	let Some(how) = how else {
		return;
	};
	env.store.log(&format!(
		"background command {} ({}) ended: {how:?}",
		row.number, row.id
	));
	// A row whose end is not written still reads as running and holds one
	// of the places a running command takes, so the end is written again
	// until the table takes it.
	let mut refused = false;
	while let Err(error) = background::end(root, row.number, how.clone(), now()) {
		if !std::mem::replace(&mut refused, true) {
			env.store.log(&format!(
				"recording the end of background command {}, and trying again: {error}",
				row.number
			));
		}
		sleep(RECORD_AGAIN).await;
	}
	if refused {
		env.store
			.log(&format!("recorded the end of background command {}", row.number));
	}
}

/// A running command and the terminal a reader follows it by.
struct Shown<'a, R: Rooms> {
	env: &'a Env<'a, R>,
	number: u64,
	handle: Handle,
	process: Process,
	output: Output,
	stop: Rc<Notify>,
	typed: Typed,
	tail: Tail,
	/// When output not yet saved is saved.
	save_at: Instant,
	/// Whether the terminal still takes what the command prints.
	following: bool,
}

/// Show the command's terminal, then mark its row as running, then start it,
/// so a command never runs where no reader can see it. The asking verb waits
/// for the row to run, so its turn goes on until the terminal is linked under
/// the turn's transcript. A command that does not start withdraws the
/// terminal, and the failure is the reason the command's agent reads. A line
/// or an entry that links it before its command failed to start stays, and
/// its card reads as lost. None says its agent stopped it before it ran.
async fn start<'a, R: Rooms>(
	env: &'a Env<'a, R>,
	row: &Row,
	stop: Rc<Notify>,
	queue: input::Queue,
) -> Result<Option<Shown<'a, R>>, String> {
	let said = |error: crate::bot::error::Error| error.to_string();
	if !row.directory.is_dir() {
		return Err(format!("{} is not a directory", row.directory.display()));
	}
	let groups = env.store.groups().map_err(said)?;
	let record = format!("background-{}", row.number);
	crate::bot::group::require_vacant(&groups, &record).map_err(said)?;
	let pty = background::process::Terminal::open(Size::DEFAULT)
		.map_err(|error| format!("opening a terminal for the command: {error}"))?;
	let control = Control {
		word: Word::new(OPERATE).ok_or("the control's word was refused")?,
		reference: CONTROL,
	};
	let state = Terminal::new(
		Record::titled(&row.id),
		row.command.clone(),
		Size::DEFAULT,
		Some(control),
	)
	.map_err(|refusal| format!("the terminal was refused: {refusal}"))?;
	fault::slow_command().await;
	let handle = show(env, row, &state).await?;
	env.background.shown(row.number, handle);
	match background::begin(env.store.root(), row.number) {
		Ok(true) => {}
		Ok(false) => {
			withdraw(env, row.number, handle).await;
			return Ok(None);
		}
		Err(error) => {
			withdraw(env, row.number, handle).await;
			return Err(said(error));
		}
	}
	let (process, output, input) = match pty.start(&row.command, &row.directory, &groups, &record) {
		Ok(started) => started,
		Err(error) => {
			withdraw(env, row.number, handle).await;
			return Err(said(error));
		}
	};
	env.store.log(&format!(
		"background command {} ({}) started in {}",
		row.number,
		row.id,
		row.directory.display()
	));
	Ok(Some(Shown {
		env,
		number: row.number,
		handle,
		process,
		output,
		stop,
		typed: queue.open(input),
		tail: Tail::new(state),
		save_at: Instant::now(),
		following: true,
	}))
}

/// Host the command's terminal and give its handle. While the asking turn's
/// record is fed, the terminal opens under the turn's transcript and an entry
/// of the record links it. Otherwise, or when that fails, the terminal is
/// shared on a line of its own, and a line the session refused withdraws it.
async fn show<R: Rooms>(env: &Env<'_, R>, row: &Row, state: &Terminal) -> Result<Handle, String> {
	if let Some(feed) = env.feed(row.turn)
		&& let Some((transcript, number)) = feed.under()
	{
		// tolerant: a host that answers after the deadline holds a terminal
		// nothing links, which lasts only as its transcript does.
		match within(HOSTING_DEADLINE, env.rooms.open(state, Some((transcript, number)))).await {
			Ok(handle) if feed.command(&row.id, number) => return Ok(handle),
			Ok(handle) => withdraw(env, row.number, handle).await,
			Err(error) => env.store.log(&format!(
				"opening background command {} under its turn's transcript, and giving it a line of its own: {}",
				row.number, error.message
			)),
		}
	}
	let share = shown(env.config);
	let operation = identity::new_action(env.store.root()).map_err(|error| error.to_string())?;
	// tolerant: a host that answers after the deadline holds a terminal no
	// line links, which lasts only as the connection does.
	let hosted = within(HOSTING_DEADLINE, env.rooms.host(state, &share))
		.await
		.map_err(|error| error.message)?;
	let posted = match LineLinks::new([hosted.link]) {
		Ok(links) => {
			let conversation = ConversationId::new(row.scope.conversation());
			post(env.rooms, env.store, &conversation, &operation, links).await
		}
		Err(invalid) => Err(invalid.to_string()),
	};
	match posted {
		Ok(()) => Ok(hosted.handle),
		Err(reason) => {
			withdraw(env, row.number, hosted.handle).await;
			Err(reason)
		}
	}
}

/// Withdraw the terminal of command `number`, which no reader should follow.
async fn withdraw<R: Rooms>(env: &Env<'_, R>, number: u64, handle: Handle) {
	if let Err(error) = within(HOSTING_DEADLINE, env.rooms.withdraw(handle)).await {
		// tolerant: the object lasts only as the connection does.
		env.store.log(&format!(
			"withdrawing the terminal of background command {number}: {}",
			error.message
		));
	}
}

/// Post the wordless line that carries `links`, and keep it when the
/// session answers that it committed. The line is refused when the session
/// is known to have committed nothing: it could not be reached for a base,
/// it refused the send before dispatching it, or it answered that the send
/// conflicted. An answer that leaves the line open leaves the receipt to the
/// bot's look at the receipts this access holds (`opens::action::settle`),
/// which keeps a line that commits later and settles one that never will, so
/// the bot never gives back a send that may still post.
async fn post<R: Rooms>(
	rooms: &R,
	store: &Store,
	conversation: &ConversationId,
	operation: &str,
	links: LineLinks,
) -> Result<(), String> {
	let does = Does::Say {
		links,
		place: Spot::default(),
	};
	let line = Outgoing {
		conversation,
		operation,
		text: "",
		does: &does,
	};
	let base = within(SEND_DEADLINE, rooms.base())
		.await
		.map_err(|error| format!("posting the command's line: {}", error.message))?;
	let unkept = match within(SEND_DEADLINE, rooms.send(&line, base)).await {
		Err(error) if error.refused_before_dispatch => {
			return Err(format!("the session refused the command's line: {}", error.message));
		}
		Err(error) => error.message,
		Ok(Outcome::Conflict) => return Err("the session committed none of the command's line".into()),
		Ok(Outcome::Committed) => match within(SEND_DEADLINE, rooms.keep(&line, base)).await {
			Ok(_) => return Ok(()),
			Err(error) => error.message,
		},
		Ok(outcome) => format!("the session answered {outcome:?}"),
	};
	// tolerant: the send may still commit, and the look at this access's
	// receipts settles it. The command runs and reads the same either way.
	store.log(&format!(
		"the line of a background command is not kept yet, and the bot's look at its receipts settles it: {unkept}"
	));
	Ok(())
}

impl<R: Rooms> Shown<'_, R> {
	/// Follow the command until it exits or is stopped, end its terminal,
	/// and say how it ended.
	async fn follow(mut self) -> End {
		let mut buffer = vec![0; MAX_WRITE_BYTES];
		let mut next = Instant::now();
		// Whether a process still holds the command's end of the terminal.
		let mut open = true;
		let stop = self.stop.clone();
		let stopped = loop {
			tokio::select! {
				() = stop.notified() => break true,
				exited = self.process.exited() => {
					if let Err(error) = exited {
						self.env.store.log(&format!(
							"watching background command {}: {error}",
							self.number
						));
					}
					break false;
				}
				read = paced(&self.output, &mut buffer, next), if open => match read {
					Ok(count) if count > 0 => {
						self.wrote(&buffer[..count]).await;
						next = Instant::now() + PACE;
					}
					_ => open = false,
				},
				() = sleep_until(self.save_at), if self.tail.unsaved() => self.save(),
				typed = self.typed.step() => {
					if let Err(error) = typed {
						// tolerant: the terminal takes no more, so what was
						// typed has nowhere to go, and the next call is refused.
						self.env.store.log(&format!(
							"typing into background command {}: {error}",
							self.number
						));
					}
				}
			}
		};
		// Typing ends with the follow, so a call from here on is refused
		// rather than taken by a terminal nothing writes.
		self.typed.close();
		// A command that exited may have printed after the last read.
		for _ in 0..LAST_WRITES {
			if stopped || !open {
				break;
			}
			match timeout(LAST_WORDS, self.output.read(&mut buffer)).await {
				Ok(Ok(count)) if count > 0 => self.wrote(&buffer[..count]).await,
				_ => break,
			}
		}
		self.save();
		let Self {
			env,
			number,
			handle,
			process,
			..
		} = self;
		let how = process.finish(stopped).await;
		let status = match how {
			End::Exited(code) => Status::Exited(code),
			End::Stopped => Status::Stopped,
			End::Lost | End::Failed(_) => Status::Lost,
		};
		// A terminal that stopped following still takes its end, so its
		// readers learn the command ended even when they missed output.
		if let Err(error) = within(
			HOSTING_DEADLINE,
			env.rooms.change::<Terminal>(handle, &Change::End(status)),
		)
		.await
		{
			env.store.log(&format!(
				"ending the terminal of background command {number}, so it is withdrawn: {}",
				error.message
			));
			withdraw(env, number, handle).await;
		}
		how
	}

	/// Take what the command printed: to its agent's file, and to the
	/// terminal while the terminal follows.
	async fn wrote(&mut self, bytes: &[u8]) {
		if !self.tail.unsaved() {
			self.save_at = Instant::now() + SAVE_AFTER;
		}
		let change = Change::Write(bytes.to_vec());
		if let Err(refusal) = self.tail.push(&change) {
			// tolerant: the agent's copy misses this write, and the reader's
			// terminal still takes it.
			self.env.store.log(&format!(
				"keeping the output of background command {}: {refusal}",
				self.number
			));
		}
		if !self.following {
			return;
		}
		if let Err(error) = within(
			HOSTING_DEADLINE,
			self.env.rooms.change::<Terminal>(self.handle, &change),
		)
		.await
		{
			self.following = false;
			self.env.store.log(&format!(
				"the terminal stops following background command {}, and the command goes on: {}",
				self.number, error.message
			));
		}
	}
}

impl<R: Rooms> Shown<'_, R> {
	/// Save the command's latest output where its agent reads it.
	fn save(&mut self) {
		if let Err(error) = self.tail.save(self.env.store.root(), self.number) {
			self.env.store.log(&format!(
				"saving the output of background command {}: {error}",
				self.number
			));
		}
	}
}

/// Read the command's next output, no sooner than `from`.
async fn paced(output: &Output, into: &mut [u8], from: Instant) -> std::io::Result<usize> {
	sleep_until(from).await;
	output.read(into).await
}

mod input;

#[cfg(test)]
mod tests;
