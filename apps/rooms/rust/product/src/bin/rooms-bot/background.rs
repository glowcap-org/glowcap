//! A background command is a shell command a turn starts and leaves running.
//! The turn's verb writes a row that asks for it, naming the turn. The
//! serving bot starts it, shows it as a terminal, and ends it when it is
//! stopped or the bot stops serving. The terminal opens under the asking
//! turn's transcript while that turn's record is still fed, and on a line of
//! its own in the conversation otherwise.
//!
//! A command belongs to the conversation that asked for it, by the scope a
//! reminder holds, so no other conversation's turn lists it or stops it. Only
//! a bot whose operator set `full` permission starts one, because the command
//! runs with the bot's own rights and outside any harness's sandbox.
//!
//! The bot keeps a copy of each command's terminal, and the latest of what it
//! draws in a file beside the table, which is how the command's agent reads
//! its output.
pub mod process;

use super::{error::Error, ledger::TurnId, request, rooms::Scope, table::Table};
use rooms_application::{
	archive::MAX_CONVERSATION_BYTES,
	live::{
		Live,
		terminal::{self, Change, MAX_COMMAND_BYTES, Screen, Terminal},
	},
};
use rooms_platform::storage::{self, atomic};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};

/// The most rows the table holds, running and ended.
const MAX_ROWS: usize = 32;
/// The most commands one bot runs at once.
pub const MAX_RUNNING: usize = 4;
/// The longest directory a command runs in: Linux's `PATH_MAX`.
const MAX_DIRECTORY_BYTES: usize = 4096;
/// The longest reason a command never ran, which can name its directory.
const MAX_REASON_BYTES: usize = MAX_DIRECTORY_BYTES + 1024;
/// The most bytes one row takes in the table's JSON. JSON writes any byte
/// in at most six (`\u001f`), and the fixed fields fit in the rest.
const MAX_ROW_BYTES: usize =
	6 * (MAX_COMMAND_BYTES + MAX_DIRECTORY_BYTES + MAX_REASON_BYTES + MAX_CONVERSATION_BYTES) + 1024;
/// How long an ended command's row and output stay readable, in seconds.
const KEPT_SECS: u64 = 60 * 60;
/// The most bytes of drawn output the agent reads of one command.
const MAX_SHOWN_BYTES: usize = 32 * 1024;

/// How a command ended.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum End {
	/// It exited by itself with this status.
	Exited(i32),
	/// A reader or its agent stopped it.
	Stopped,
	/// The bot stopped serving while it ran.
	Lost,
	/// It never ran, for this reason.
	Failed(Reason),
}

/// Why a command never ran, in the bot's own words and at most
/// [`MAX_REASON_BYTES`], so every row the table holds has a size it can
/// still write.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(try_from = "String", into = "String")]
pub struct Reason(String);

impl Reason {
	/// The reason `said`, cut on a character to fit with an ellipsis.
	pub fn cut(mut said: String) -> Self {
		if said.len() > MAX_REASON_BYTES {
			let mut end = MAX_REASON_BYTES - '…'.len_utf8();
			while !said.is_char_boundary(end) {
				end -= 1;
			}
			said.truncate(end);
			said.push('…');
		}
		Self(said)
	}

	pub fn as_str(&self) -> &str {
		&self.0
	}
}

impl TryFrom<String> for Reason {
	type Error = String;

	fn try_from(said: String) -> Result<Self, String> {
		if said.len() > MAX_REASON_BYTES {
			return Err(format!(
				"a background command's reason takes at most {MAX_REASON_BYTES} bytes"
			));
		}
		Ok(Self(said))
	}
}

impl From<Reason> for String {
	fn from(reason: Reason) -> Self {
		reason.0
	}
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum State {
	/// A turn asked for it and the serving bot has not started it.
	Asked,
	/// It runs. `stop` says its agent asked the serving bot to end it.
	Running {
		stop: bool,
	},
	Ended {
		how: End,
		at: u64,
	},
}

/// One command a turn asked for.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Row {
	/// Names the row's files and its process group's record. A number is
	/// never given to a second row.
	pub number: u64,
	pub scope: Scope,
	/// The turn that asked for it, whose transcript shows it.
	pub turn: TurnId,
	pub id: String,
	pub command: String,
	/// Where the command runs: where its agent stood when it asked.
	pub directory: PathBuf,
	pub asked: u64,
	pub state: State,
}

impl Row {
	/// Ask for the command to end: one that has not started ends here, and
	/// one that ended already stays as it ended. Whether the row changed.
	fn ask_stop(&mut self, at: u64) -> bool {
		match self.state {
			State::Asked => {
				self.state = State::Ended { how: End::Stopped, at };
				true
			}
			State::Running { stop: false } => {
				self.state = State::Running { stop: true };
				true
			}
			State::Running { stop: true } | State::Ended { .. } => false,
		}
	}

	fn valid(&self) -> bool {
		self.scope.valid()
			&& valid_id(&self.id).is_ok()
			&& valid_command(&self.command).is_ok()
			&& valid_directory(&self.directory).is_ok()
	}

	/// Whether the command is still to start or still runs.
	pub fn active(&self) -> bool {
		!matches!(self.state, State::Ended { .. })
	}

	fn report(&self) -> Value {
		let mut report = json!({"id": self.id, "command": self.command});
		let state = match &self.state {
			State::Asked => "starting",
			State::Running { stop: false } => "running",
			State::Running { stop: true } => "stopping",
			State::Ended { how, .. } => match how {
				End::Exited(code) => {
					report["code"] = json!(code);
					"exited"
				}
				End::Stopped => "stopped",
				End::Lost => "lost",
				End::Failed(reason) => {
					report["reason"] = json!(reason.as_str());
					"failed"
				}
			},
		};
		report["state"] = json!(state);
		report
	}
}

#[derive(Default, Serialize, Deserialize)]
struct Commands {
	/// The number the next row takes.
	next: u64,
	rows: Vec<Row>,
}

impl Table for Commands {
	const DIRECTORY: &'static str = "background";
	const FILE: &'static str = "commands.json";
	const MAX_BYTES: usize = MAX_ROWS * MAX_ROW_BYTES;

	fn valid(&self) -> bool {
		self.rows.len() <= MAX_ROWS && self.rows.iter().all(|row| row.number < self.next && row.valid())
	}
}

impl Commands {
	/// Drop the rows `gone` names, with the output kept for each.
	fn forget(&mut self, root: &Path, gone: impl Fn(&Row) -> bool) -> bool {
		let before = self.rows.len();
		self.rows.retain(|row| {
			let keep = !gone(row);
			if !keep {
				// best-effort: output left behind is bounded, and its number
				// names no later row.
				let _ = std::fs::remove_file(tail_path(root, row.number));
			}
			keep
		});
		self.rows.len() != before
	}

	fn find(&mut self, number: u64) -> Option<&mut Row> {
		self.rows.iter_mut().find(|row| row.number == number)
	}

	fn named(&mut self, scope: &Scope, id: &str) -> Result<&mut Row, Error> {
		self.rows
			.iter_mut()
			.rev()
			.find(|row| &row.scope == scope && row.id == id)
			.ok_or_else(|| Error::Usage("no such background command in this conversation".into()))
	}
}

fn valid_id(id: &str) -> Result<(), Error> {
	request::valid_id("background command", id)
}

fn valid_directory(directory: &Path) -> Result<(), Error> {
	// The table is JSON, which holds a directory only as UTF-8 text.
	if !directory.is_absolute() || directory.to_str().is_none() || directory.as_os_str().len() > MAX_DIRECTORY_BYTES {
		return Err(Error::Usage(format!(
			"a background command runs in an absolute UTF-8 directory of at most {MAX_DIRECTORY_BYTES} bytes"
		)));
	}
	Ok(())
}

fn valid_command(command: &str) -> Result<(), Error> {
	terminal::check_command(command).map_err(|_| {
		Error::Usage(format!(
			"a background command takes 1 to {MAX_COMMAND_BYTES} bytes of shell text, with no control character but a newline or a tab"
		))
	})
}

/// What a turn asks to run.
pub struct Asking<'a> {
	pub turn: TurnId,
	pub id: &'a str,
	pub command: &'a str,
	pub directory: &'a Path,
}

/// Ask the serving bot to run a command. Asking again for a command that is
/// starting or running under the same id answers that command and changes
/// nothing, and an ended command gives its id to the new one. `spend` takes
/// the turn's place for a command that is new.
pub fn ask(
	root: &Path,
	scope: Scope,
	asking: Asking<'_>,
	at: u64,
	spend: impl FnOnce() -> Result<(), Error>,
) -> Result<Value, Error> {
	let Asking {
		turn,
		id,
		command,
		directory,
	} = asking;
	valid_id(id)?;
	valid_command(command)?;
	valid_directory(directory)?;
	Commands::edit(root, |table| {
		let pruned = table.forget(
			root,
			|row| matches!(row.state, State::Ended { at: ended, .. } if ended.saturating_add(KEPT_SECS) <= at),
		);
		if let Some(row) = table
			.rows
			.iter()
			.find(|row| row.scope == scope && row.id == id && row.active())
		{
			if row.command == command && row.directory == directory {
				return Ok((row.report(), pruned));
			}
			return Err(Error::Usage(format!(
				"a background command named {id} already runs in this conversation. Stop it first, or take another id"
			)));
		}
		if table.rows.iter().filter(|row| row.active()).count() >= MAX_RUNNING {
			return Err(Error::Usage(format!(
				"this bot already runs {MAX_RUNNING} background commands. Stop one first"
			)));
		}
		spend()?;
		table.forget(root, |row| row.scope == scope && row.id == id);
		// Fewer rows are active than the table holds, so a full table has an
		// ended row to give up, and rows stand oldest first.
		while table.rows.len() >= MAX_ROWS {
			let Some(oldest) = table.rows.iter().find(|row| !row.active()).map(|row| row.number) else {
				break;
			};
			table.forget(root, |row| row.number == oldest);
		}
		let row = Row {
			number: table.next,
			scope,
			turn,
			id: id.into(),
			command: command.into(),
			directory: directory.into(),
			asked: at,
			state: State::Asked,
		};
		table.next += 1;
		let report = row.report();
		table.rows.push(row);
		Ok((report, true))
	})
}

/// The conversation's commands, oldest first.
pub fn list(root: &Path, scope: &Scope) -> Result<Value, Error> {
	let table = Commands::read(root)?;
	Ok(json!(
		table
			.rows
			.iter()
			.filter(|row| &row.scope == scope)
			.map(Row::report)
			.collect::<Vec<_>>()
	))
}

/// One command of the conversation, with the latest of what it printed.
pub fn show(root: &Path, scope: &Scope, id: &str) -> Result<Value, Error> {
	valid_id(id)?;
	let mut table = Commands::read(root)?;
	let row = table.named(scope, id)?;
	let mut report = row.report();
	report["output"] = json!(output(root, row.number)?);
	Ok(report)
}

/// Ask the serving bot to end a command. One that has not started ends here,
/// and one that ended already stays as it ended.
pub fn stop(root: &Path, scope: &Scope, id: &str, at: u64) -> Result<Value, Error> {
	valid_id(id)?;
	Commands::edit(root, |table| {
		let row = table.named(scope, id)?;
		let changed = row.ask_stop(at);
		Ok((row.report(), changed))
	})
}

/// Ask the serving bot to end every command turn `turn` asked for, as
/// [`stop`] ends one, because a reader stopped the turn.
pub fn stop_turn(root: &Path, turn: TurnId, at: u64) -> Result<(), Error> {
	if super::fault::fails(super::fault::Fail::StopCommands) {
		return Err(Error::Storage(storage::StorageError::Io(
			std::io::Error::from_raw_os_error(5),
		)));
	}
	Commands::edit(root, |table| {
		let mut changed = false;
		for row in table.rows.iter_mut().filter(|row| row.turn == turn) {
			changed |= row.ask_stop(at);
		}
		Ok(((), changed))
	})
}

/// End every command a serving bot that stopped left starting or running.
/// Its processes ended with it.
pub fn recover(root: &Path, at: u64) -> Result<(), Error> {
	if Commands::mark(root)?.is_none() {
		return Ok(());
	}
	Commands::edit(root, |table| {
		let mut changed = false;
		for row in table.rows.iter_mut().filter(|row| row.active()) {
			row.state = State::Ended { how: End::Lost, at };
			changed = true;
		}
		Ok(((), changed))
	})
}

/// What tells one write of the table from the next, or nothing when no turn
/// has asked for a command.
pub fn mark(root: &Path) -> Result<Option<super::table::Mark>, Error> {
	Commands::mark(root)
}

/// The table's rows, read once its last write is confirmed.
pub fn rows(root: &Path) -> Result<Vec<Row>, Error> {
	Ok(Commands::confirmed(root)?.rows)
}

/// Mark the command numbered `number` as running. False says it is no
/// longer waiting to start, so it must not be started.
pub fn begin(root: &Path, number: u64) -> Result<bool, Error> {
	Commands::edit(root, |table| match table.find(number) {
		Some(row) if row.state == State::Asked => {
			row.state = State::Running { stop: false };
			Ok((true, true))
		}
		_ => Ok((false, false)),
	})
}

/// Record how the command numbered `number` ended.
pub fn end(root: &Path, number: u64, how: End, at: u64) -> Result<(), Error> {
	Commands::edit(root, |table| match table.find(number) {
		Some(row) if row.active() => {
			row.state = State::Ended { how, at };
			Ok(((), true))
		}
		_ => Ok(((), false)),
	})
}

fn tail_path(root: &Path, number: u64) -> PathBuf {
	root.join(Commands::DIRECTORY).join(tail_name(number))
}

fn tail_name(number: u64) -> String {
	format!("{number}.tail")
}

/// A copy of a command's terminal, kept so its agent can read what it draws.
pub struct Tail {
	terminal: Terminal,
	/// Whether the terminal changed since it was last saved.
	unsaved: bool,
}

impl Tail {
	pub fn new(terminal: Terminal) -> Self {
		Self {
			terminal,
			unsaved: false,
		}
	}

	/// Take what the command just wrote, trimming the oldest bytes as the
	/// reader's terminal does.
	pub fn push(&mut self, write: &Change) -> Result<(), terminal::Refusal> {
		for trim in self.terminal.fit(write)? {
			self.terminal.apply(trim)?;
		}
		self.terminal.apply(write.clone())?;
		self.unsaved = true;
		Ok(())
	}

	/// Whether the bytes changed since they were last saved.
	pub fn unsaved(&self) -> bool {
		self.unsaved
	}

	/// Write the latest of what the terminal draws where the command's agent
	/// reads it, when it changed since the last write. A write that fails is
	/// not tried again until the command prints more.
	pub fn save(&mut self, root: &Path, number: u64) -> Result<(), Error> {
		if std::mem::take(&mut self.unsaved) {
			let text = shown(&self.terminal.screen());
			atomic::replace_at(&root.join(Commands::DIRECTORY), &tail_name(number), [text.as_bytes()])?;
		}
		Ok(())
	}
}

/// The latest of what `screen` draws, as a terminal of its size shows it:
/// escape sequences are applied, not shown. Past [`MAX_SHOWN_BYTES`] the
/// oldest text goes, up to the end of a line when one ends near the cut.
fn shown(screen: &Screen) -> String {
	let mut text = String::new();
	for row in screen.history().chain(screen.rows()) {
		text.push_str(&row.text());
		if !row.wrapped() {
			text.push('\n');
		}
	}
	text.truncate(text.trim_end().len());
	if text.len() > MAX_SHOWN_BYTES {
		let mut least = text.len() - MAX_SHOWN_BYTES;
		while !text.is_char_boundary(least) {
			least += 1;
		}
		let reach = &text.as_bytes()[least..text.len().min(least + MAX_SHOWN_BYTES / 2)];
		let cut = reach
			.iter()
			.position(|byte| *byte == b'\n')
			.map_or(least, |at| least + at + 1);
		text.drain(..cut);
	}
	text
}

/// What the command numbered `number` drew last, as its tail saved it.
fn output(root: &Path, number: u64) -> Result<String, Error> {
	let Some(bytes) = storage::read(&tail_path(root, number), MAX_SHOWN_BYTES)? else {
		return Ok(String::new());
	};
	Ok(String::from_utf8_lossy(&bytes).into_owned())
}

#[cfg(test)]
mod tests;
