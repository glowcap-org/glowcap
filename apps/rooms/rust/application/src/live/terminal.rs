//! The terminal kind: one command's output as bytes, with a size and an end.
//!
//! The source keeps the bytes exactly as the command wrote them. When it
//! trims the start, it keeps the lexer state at the new start and the modes
//! the trimmed bytes left set, such as a full-screen program's screen. A reader
//! turns the bytes it holds into a grid with `Screen`. The bytes are what a
//! terminal receives, so a line ends with a carriage return and a line feed.
//!
//! Outline shows the command, the size, and how it ended, and none of what
//! it wrote. Full shows the bytes to a follower at whole depth. Brief depth
//! is the outline, so a line that links a terminal says what is running and
//! the modal shows what it printed. A copy without the bytes says so, so its
//! reader can tell output it may not see from a command that printed nothing.

pub mod drawing;
use crate::live::{
	Control, Follow, Held, Live, Numbers, Share, ShownReference,
	plain::{self, JSON_COST, MAX_TITLE_BYTES, NotPlain},
};
use alloc::{string::String, vec::Vec};
use modes::Modes;
use parse::Parser;
use serde::{Deserialize, Deserializer, Serialize};

mod modes;
mod parse;
mod printed;
mod row;
mod screen;
#[cfg(test)]
mod tests;
mod width;

pub use printed::printed;
pub use row::{Cell, Color, Row, Style};
pub use screen::{Cursor, MAX_HISTORY_CELLS, MAX_HISTORY_ROWS, Screen};

/// The word a link names a terminal by.
pub const KIND: &str = "terminal";

/// The verb a reader calls a terminal's control with to stop the command. It
/// takes nothing and answers nothing.
pub const STOP: &str = "stop";
/// The verb a reader calls a terminal's control with to type into the
/// command. It takes the bytes typed, at least one and at most
/// the live-control call budget, and answers
/// nothing.
pub const INPUT: &str = "input";
/// The most bytes a terminal holds. Past it the source trims the oldest.
pub const MAX_BYTES: usize = 256 * 1024;
/// The most bytes in one write, a fraction of the bound so one write cannot
/// push out everything a reader was looking at.
pub const MAX_WRITE_BYTES: usize = 16 * 1024;
/// The widest and tallest a terminal is. Together they bound a reader's grid.
pub const MAX_COLUMNS: u16 = 320;
pub const MAX_ROWS: u16 = 120;
/// The longest command a terminal names.
pub const MAX_COMMAND_BYTES: usize = 4096;
/// The most bytes one send of a terminal takes: a whole snapshot, with its
/// bytes as base64, its title and command with every character a quote, its
/// modes at their longest, and the names and numbers around them. A step is
/// one write, which is less.
const MAX_SENT_BYTES: usize =
	MAX_BYTES.div_ceil(3) * 4 + JSON_COST * (MAX_TITLE_BYTES + MAX_COMMAND_BYTES) + MAX_MODES_BYTES + FRAME_BYTES;
/// The longest a screen's modes encode: every mode away from its ground,
/// each style with both colors as red, green, and blue and every mark, and
/// a scroll region with both rows.
const MAX_MODES_BYTES: usize = 338;
/// The most bytes one change takes: the longest write as base64, with the
/// names and numbers around it, which every other change fits within.
const MAX_CHANGE_BYTES: usize = MAX_WRITE_BYTES.div_ceil(3) * 4 + FRAME_BYTES;
const FRAME_BYTES: usize = 768;
/// Largest discarded byte count representable exactly in a browser.
const MAX_GONE: u64 = crate::fields::MAX_SAFE_INTEGER;
/// The fewest bytes the source trims when it needs room. Trimming moves
/// every byte it keeps, so it happens once for many writes.
pub const TRIM_BYTES: usize = MAX_BYTES / 8;
/// How far past the bytes it must trim the source looks for the end of a
/// line, so a reader who arrives later starts at the start of one.
pub const TRIM_REACH: usize = 4096;

/// Why a terminal refuses a change or a state.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
	/// The command ended, and an ended terminal takes no more output.
	Ended,
	/// The change would end a terminal with the word for one still running.
	Running,
	/// The title is not one line of plain text, or the command not plain lines.
	Text,
	/// A value is empty or past its own bound.
	Size,
	/// The trim names more bytes than the terminal holds, or none.
	Trim,
	/// An ended terminal holds a control.
	Control,
	/// The copy holds none of the output, so it takes none.
	Withheld,
	/// An invalid lexer checkpoint at the start of retained output.
	Prefix,
}
impl From<NotPlain> for Refusal {
	fn from(not: NotPlain) -> Self {
		match not {
			NotPlain::Size => Self::Size,
			NotPlain::Text => Self::Text,
		}
	}
}
impl core::fmt::Display for Refusal {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		f.write_str(match self {
			Self::Ended => "the command has ended",
			Self::Running => "a terminal ends with how it ended",
			Self::Text => "a terminal's title is one line of plain text, and its command plain lines",
			Self::Size => "a value in the terminal is empty or past its bound",
			Self::Trim => "a trim must name bytes the terminal holds",
			Self::Control => "an ended terminal holds no control",
			Self::Withheld => "this copy of the terminal holds none of its output",
			Self::Prefix => "the terminal output prefix is invalid",
		})
	}
}
impl core::error::Error for Refusal {}
impl From<Refusal> for String {
	fn from(refusal: Refusal) -> Self {
		alloc::format!("{refusal}")
	}
}

/// A terminal's width and height in cells.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Size {
	pub columns: u16,
	pub rows: u16,
}
impl Size {
	/// The size a command gets when nobody has opened its terminal.
	pub const DEFAULT: Self = Self { columns: 80, rows: 24 };

	fn check(self) -> Result<(), Refusal> {
		let fits = (1..=MAX_COLUMNS).contains(&self.columns) && (1..=MAX_ROWS).contains(&self.rows);
		if fits { Ok(()) } else { Err(Refusal::Size) }
	}
}

/// Whether the command is running, and how it ended when it is not. Lost is
/// the session's word for a command that went away without saying.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Status {
	Running,
	Exited(i32),
	Stopped,
	Lost,
}

/// What a copy holds of the command's output.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum Output {
	/// The bytes held, oldest first, and how many were written before the
	/// first of them, which the source trimmed.
	Kept {
		gone: u64,
		#[serde(with = "crate::base64::as_text")]
		bytes: Vec<u8>,
	},
	/// None of it: the share shows only the outline, or the follower asked
	/// for the brief.
	Withheld,
}

/// Whether `command` is one a terminal can name: shell text of 1 to
/// [`MAX_COMMAND_BYTES`] bytes, with no control character but a newline or a
/// tab. A starter asks this before it runs the command.
pub fn check_command(command: &str) -> Result<(), Refusal> {
	if command.trim().is_empty() {
		return Err(Refusal::Size);
	}
	Ok(plain::check_lines(command, MAX_COMMAND_BYTES)?)
}

/// One command's terminal.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Terminal {
	/// What the terminal is called, such as the name its starter gave it.
	title: String,
	/// The command it runs, as it was asked.
	command: String,
	size: Size,
	status: Status,
	control: Option<Control>,
	output: Output,
	/// The lexer where the trimmed bytes left it.
	#[serde(default, skip_serializing_if = "Parser::ground", deserialize_with = "carried")]
	prefix: Parser,
	/// What the trimmed bytes left set, which a screen starts from.
	#[serde(default, skip_serializing_if = "Modes::ground", deserialize_with = "carried")]
	modes: Modes,
}

/// Read a field a state leaves out when it is what a fresh terminal holds,
/// so a state that spells that out is refused.
fn carried<'de, T: Deserialize<'de> + Default + PartialEq, D: Deserializer<'de>>(from: D) -> Result<T, D::Error> {
	let value = T::deserialize(from)?;
	if value == T::default() {
		return Err(serde::de::Error::custom(
			"a state leaves out what a fresh terminal holds",
		));
	}
	Ok(value)
}

/// One change to a terminal.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Change {
	/// The command wrote these bytes.
	Write(#[serde(with = "crate::base64::as_text")] Vec<u8>),
	/// The source gave up this many of the oldest bytes.
	Trim(u32),
	/// The size every held byte is drawn at from now on. Nothing reflows: a
	/// reader draws the bytes again at this size.
	Resize(Size),
	/// The reference that types into the command and stops it, or nothing
	/// when the command takes neither.
	Control(Option<Control>),
	/// The command ended. Its control goes with it, and an ended terminal
	/// takes no further change.
	End(Status),
}

impl Terminal {
	/// A running command with nothing written.
	pub fn new(title: String, command: String, size: Size, control: Option<Control>) -> Result<Self, Refusal> {
		let terminal = Self {
			title,
			command,
			size,
			status: Status::Running,
			control,
			prefix: Parser::default(),
			modes: Modes::default(),
			output: Output::Kept {
				gone: 0,
				bytes: Vec::new(),
			},
		};
		terminal.check()?;
		Ok(terminal)
	}

	pub fn title(&self) -> &str {
		&self.title
	}
	pub fn command(&self) -> &str {
		&self.command
	}
	pub fn size(&self) -> Size {
		self.size
	}
	pub fn status(&self) -> Status {
		self.status
	}
	pub fn control(&self) -> Option<&Control> {
		self.control.as_ref()
	}
	pub fn output(&self) -> &Output {
		&self.output
	}
	/// The bytes held, oldest first, which a withheld copy has none of.
	pub fn bytes(&self) -> &[u8] {
		match &self.output {
			Output::Kept { bytes, .. } => bytes,
			Output::Withheld => &[],
		}
	}
	/// The screen the bytes held draw, read from the lexer state at their
	/// start.
	pub fn screen(&self) -> Screen {
		let mut screen = Screen::after_trim(self.size, self.prefix.clone(), self.modes);
		screen.feed(self.bytes());
		screen
	}
	/// How many bytes were written before the first one held.
	pub fn gone(&self) -> u64 {
		match self.output {
			Output::Kept { gone, .. } => gone,
			Output::Withheld => 0,
		}
	}

	fn check(&self) -> Result<(), Refusal> {
		plain::check(&self.title, MAX_TITLE_BYTES)?;
		check_command(&self.command)?;
		if self.bytes().len() > MAX_BYTES || self.gone() > MAX_GONE {
			return Err(Refusal::Size);
		}
		if !self.prefix.valid_prefix()
			|| !self.modes.valid()
			|| (self.gone() == 0 && !(self.prefix.ground() && self.modes.ground()))
		{
			return Err(Refusal::Prefix);
		}
		if self.status != Status::Running && self.control.is_some() {
			return Err(Refusal::Control);
		}
		self.size.check()
	}

	/// The output a write or a trim changes, which a withheld copy has none of.
	fn kept(&mut self) -> Result<(&mut u64, &mut Vec<u8>), Refusal> {
		match &mut self.output {
			Output::Kept { gone, bytes } => Ok((gone, bytes)),
			Output::Withheld => Err(Refusal::Withheld),
		}
	}

	/// Everything a change must meet but room for its bytes.
	fn need(&self, change: &Change) -> Result<(), Refusal> {
		let running = self.status == Status::Running;
		let withheld = self.output == Output::Withheld;
		match change {
			Change::Write(_) | Change::Trim(_) if withheld => Err(Refusal::Withheld),
			_ if !running => Err(Refusal::Ended),
			Change::Trim(count) => {
				let fits = *count > 0 && *count as usize <= self.bytes().len();
				if fits { Ok(()) } else { Err(Refusal::Trim) }
			}
			Change::Write(bytes) => {
				let fits = !bytes.is_empty() && bytes.len() <= MAX_WRITE_BYTES;
				if fits { Ok(()) } else { Err(Refusal::Size) }
			}
			Change::Resize(size) => size.check(),
			Change::Control(_) => Ok(()),
			Change::End(Status::Running) => Err(Refusal::Running),
			Change::End(_) => Ok(()),
		}
	}

	fn apply_change(&mut self, change: Change) -> Result<(), Refusal> {
		self.need(&change)?;
		match change {
			Change::Write(written) => {
				let (_, bytes) = self.kept()?;
				if bytes.len() + written.len() > MAX_BYTES {
					return Err(Refusal::Size);
				}
				bytes.extend_from_slice(&written);
			}
			Change::Trim(count) => {
				let Output::Kept { gone, bytes } = &mut self.output else {
					return Err(Refusal::Withheld);
				};
				let cut = count as usize;
				self.prefix.discard(&bytes[..cut], &mut self.modes);
				bytes.drain(..cut);
				*gone = gone.saturating_add(u64::from(count)).min(MAX_GONE);
			}
			Change::Resize(size) => self.size = size,
			Change::Control(control) => self.control = control,
			Change::End(status) => {
				self.status = status;
				self.control = None;
			}
		}
		Ok(())
	}

	/// The trim that makes room for a write. It gives up at least
	/// `TRIM_BYTES` so the next writes need none, and it ends after a line
	/// when one ends within reach.
	fn fit_change(&self, change: &Change) -> Result<Vec<Change>, Refusal> {
		self.need(change)?;
		let Change::Write(bytes) = change else {
			return Ok(Vec::new());
		};
		let held = self.bytes();
		let over = (held.len() + bytes.len()).saturating_sub(MAX_BYTES);
		if over == 0 {
			return Ok(Vec::new());
		}
		let least = over.max(TRIM_BYTES).min(held.len());
		let reach = &held[least..held.len().min(least + TRIM_REACH)];
		let count = match reach.iter().position(|byte| *byte == b'\n') {
			Some(at) => least + at + 1,
			None => least,
		};
		// The bound keeps every count of held bytes far below this limit.
		Ok(alloc::vec![Change::Trim(count as u32)])
	}
}

impl Live for Terminal {
	const KIND: &'static str = KIND;
	const MAX_SENT_BYTES: usize = MAX_SENT_BYTES;
	const MAX_CHANGE_BYTES: usize = MAX_CHANGE_BYTES;
	type Change = Change;
	type Refusal = Refusal;

	fn check(&self) -> Result<(), Refusal> {
		Terminal::check(self)
	}
	fn check_source(&self) -> Result<(), Refusal> {
		self.check()?;
		match self.output {
			Output::Kept { .. } => Ok(()),
			Output::Withheld => Err(Refusal::Withheld),
		}
	}
	fn apply(&mut self, change: Change) -> Result<(), Refusal> {
		self.apply_change(change)
	}
	fn fit(&self, change: &Change) -> Result<Vec<Change>, Refusal> {
		self.fit_change(change)
	}
	fn lost(&self) -> Option<Change> {
		(self.status == Status::Running).then_some(Change::End(Status::Lost))
	}
	fn held(&self, out: &mut Numbers) {
		out.controls
			.extend(self.control.as_ref().map(|control| control.reference));
	}
	fn shown_reference(&self, share: &Share, number: Held) -> Option<ShownReference<'_>> {
		let control = self.control.as_ref()?;
		(control.reference == number && share.controls.includes(&control.word))
			.then_some(ShownReference::Control(&control.word))
	}
	fn changes_references(change: &Change) -> bool {
		matches!(change, Change::Control(_) | Change::End(_))
	}
	fn change_held(change: &Change, out: &mut Numbers) {
		if let Change::Control(Some(control)) = change {
			out.controls.push(control.reference);
		}
	}

	fn shown(&self, follow: &Follow) -> Self {
		Self {
			title: self.title.clone(),
			command: self.command.clone(),
			size: self.size,
			status: self.status,
			control: follow.share.control(&self.control),
			prefix: if follow.whole() {
				self.prefix.clone()
			} else {
				Parser::default()
			},
			modes: if follow.whole() { self.modes } else { Modes::default() },
			output: if follow.whole() {
				self.output.clone()
			} else {
				Output::Withheld
			},
		}
	}

	fn shown_change(&self, change: &Change, follow: &Follow, out: &mut Vec<Change>) {
		match change {
			Change::Write(_) | Change::Trim(_) => {
				if follow.whole() {
					out.push(change.clone());
				}
			}
			Change::Resize(_) | Change::End(_) => out.push(change.clone()),
			Change::Control(control) => {
				let shown = follow.share.control(control);
				if shown != follow.share.control(&self.control) {
					out.push(Change::Control(shown));
				}
			}
		}
	}
}
