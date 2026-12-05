//! The reader's side of a terminal: bytes in, a grid of styled cells out.
//!
//! The bytes are untrusted, so the screen acts on a fixed set of sequences
//! and drops every other. It has no way to answer: feeding it returns
//! nothing, so a query a command writes can never become input a reader did
//! not type. It keeps nothing outside its grid and its history, so no
//! sequence reaches a title or a clipboard. Its memory is bounded by the
//! grid's size and the history's bounds whatever it is fed, and the work one
//! byte costs is bounded by the grid. An erased row holds no cells, so
//! erasing the screen or scrolling blank rows in costs its rows and not its
//! cells.
//!
//! A screen has one size for its life. A terminal draws its held bytes again
//! at its current size. Its modes are a `Modes`, which only `Modes::act`
//! changes; the screen moves the cells and positions.
use super::{
	Refusal, Size,
	modes::{self, Modes, Set},
	parse::{Action, Params, Parser},
	row::{Color, Row},
	width,
};
use alloc::{collections::VecDeque, vec::Vec};

#[cfg(test)]
mod tests;

/// The most rows that scrolled off the top a screen keeps.
pub const MAX_HISTORY_ROWS: usize = 4096;
/// The most cells those rows hold together.
pub const MAX_HISTORY_CELLS: usize = 256 * 1024;

/// Where the next character goes, and whether the command wants it drawn.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Cursor {
	pub column: u16,
	pub row: u16,
	pub visible: bool,
}

/// A cursor a command asked to keep: where it is, and whether its row is
/// full. The style it writes in is a mode.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct Kept {
	column: u16,
	row: u16,
	wrap_next: bool,
}

/// The main screen's rows and cursor, set aside while the alternate screen
/// shows. It holds nothing while the main screen shows.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct Main {
	rows: Vec<Row>,
	at: Kept,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Screen {
	size: Size,
	parser: Parser,
	rows: Vec<Row>,
	main: Main,
	history: VecDeque<Row>,
	history_cells: usize,
	column: u16,
	row: u16,
	/// The last column is written and the next character starts a new row.
	wrap_next: bool,
	kept: Kept,
	modes: Modes,
}

impl Screen {
	pub fn new(size: Size) -> Result<Self, Refusal> {
		size.check()?;
		Ok(Self::empty(size))
	}
	/// A screen nothing was written to, at a size already checked.
	pub(super) fn empty(size: Size) -> Self {
		Self::after_trim(size, Parser::default(), Modes::default())
	}

	/// A screen that starts from what a trim keeps. A screen's state is its
	/// cells, its positions, and its modes, and a trim loses the cells and the
	/// positions and keeps every mode. So every grid starts blank, every cursor
	/// at the top left, and the lexer and the modes are the ones given.
	pub(super) fn after_trim(size: Size, parser: Parser, modes: Modes) -> Self {
		let blank = || alloc::vec![Row::default(); usize::from(size.rows)];
		Self {
			size,
			parser,
			rows: blank(),
			main: Main {
				rows: if modes.alternate() { blank() } else { Vec::new() },
				at: Kept::default(),
			},
			history: VecDeque::new(),
			history_cells: 0,
			column: 0,
			row: 0,
			wrap_next: false,
			kept: Kept::default(),
			modes,
		}
	}

	pub fn size(&self) -> Size {
		self.size
	}
	/// The grid, top row first. It holds exactly as many rows as the size.
	pub fn rows(&self) -> &[Row] {
		&self.rows
	}
	/// The rows that scrolled off the top of the main screen, oldest first.
	pub fn history(&self) -> impl DoubleEndedIterator<Item = &Row> + ExactSizeIterator {
		self.history.iter()
	}
	pub fn cursor(&self) -> Cursor {
		Cursor {
			column: self.column,
			row: self.row,
			visible: self.modes.cursor(),
		}
	}
	/// Whether a full-screen program has the screen, which has no history.
	pub fn alternate(&self) -> bool {
		self.modes.alternate()
	}
	#[cfg(test)]
	pub(super) fn modes(&self) -> &Modes {
		&self.modes
	}

	/// Read more of the command's output.
	pub fn feed(&mut self, bytes: &[u8]) {
		let mut parser = core::mem::take(&mut self.parser);
		for byte in bytes {
			parser.advance(*byte, &mut |action| self.act(action));
		}
		self.parser = parser;
	}

	fn columns(&self) -> usize {
		usize::from(self.size.columns)
	}
	fn line(&mut self) -> &mut Row {
		&mut self.rows[usize::from(self.row)]
	}
	/// The background an erase leaves: the one in use.
	fn ground(&self) -> Color {
		self.modes.style().background
	}
	/// The first and last rows of the region that scrolls.
	fn region(&self) -> (u16, u16) {
		self.modes.region(self.size.rows)
	}

	/// Keep a row that left the top of the main screen, within the bounds.
	/// The bounds count cells, so the row gives up any room past its cells,
	/// which copies them once.
	fn remember(&mut self, mut row: Row) {
		row.shrink();
		self.history_cells += row.cells().len();
		self.history.push_back(row);
		while self.history.len() > MAX_HISTORY_ROWS || self.history_cells > MAX_HISTORY_CELLS {
			let Some(oldest) = self.history.pop_front() else { break };
			self.history_cells -= oldest.cells().len();
		}
	}

	fn act(&mut self, action: Action) {
		let mut shown = self.alternate();
		self.modes.act(&action);
		let mut set = false;
		modes::each(&action, |change| {
			set = true;
			self.follow(change, &mut shown);
		});
		if set {
			return;
		}
		match action {
			Action::Print(ch) => self.print(ch),
			Action::Control(0x08) => self.go(self.row, self.column.saturating_sub(1)),
			Action::Control(0x09) => self.go(self.row, (self.column / 8 + 1) * 8),
			Action::Control(0x0A..=0x0C) => self.line_feed(),
			Action::Control(0x0D) => self.go(self.row, 0),
			Action::Control(_) => {}
			Action::Escape(b'D') => self.line_feed(),
			Action::Escape(b'E') => {
				self.go(self.row, 0);
				self.line_feed();
			}
			Action::Escape(b'M') => self.reverse_line_feed(),
			Action::Escape(_) => {}
			Action::Sequence { marker: 0, params, end } => self.sequence(&params, end),
			Action::Sequence { .. } => {}
		}
	}

	fn print(&mut self, ch: char) {
		let wide = match width::cells(ch) {
			0 => return,
			cells => cells == 2,
		};
		let (columns, span) = (self.columns(), 1 + usize::from(wide));
		if span > columns {
			return;
		}
		let wraps = self.modes.wraps();
		if self.wrap_next || usize::from(self.column) + span > columns {
			if wraps {
				self.line().wrap();
				self.column = 0;
				self.line_feed();
			} else {
				self.column = (columns - span) as u16;
			}
		}
		let (at, style) = (usize::from(self.column), self.modes.style());
		self.line().put(at, ch, style, wide);
		self.wrap_next = wraps && at + span >= columns;
		self.column = (at + span).min(columns - 1) as u16;
	}

	/// Move the cursor, staying inside the grid.
	fn go(&mut self, row: u16, column: u16) {
		self.row = row.min(self.size.rows - 1);
		self.column = column.min(self.size.columns - 1);
		self.wrap_next = false;
	}

	fn line_feed(&mut self) {
		self.wrap_next = false;
		if self.row == self.region().1 {
			self.scroll(1, true);
		} else if self.row + 1 < self.size.rows {
			self.row += 1;
		}
	}
	fn reverse_line_feed(&mut self) {
		self.wrap_next = false;
		if self.row == self.region().0 {
			self.scroll(1, false);
		} else {
			self.row = self.row.saturating_sub(1);
		}
	}

	/// Scroll the region. Text that scrolls off the top of the main screen is
	/// kept in the history.
	fn scroll(&mut self, count: u16, up: bool) {
		let top = self.region().0;
		let keeps = up && top == 0 && !self.alternate();
		self.shift(top, count, up, keeps);
	}

	/// Move the rows from `from` to the bottom of the region `count` rows up
	/// or down, leaving blank rows where they were.
	fn shift(&mut self, from: u16, count: u16, up: bool, keeps: bool) {
		let (from, bottom) = (usize::from(from), usize::from(self.region().1));
		let count = usize::from(count).min(bottom + 1 - from);
		let blank = Row::erased(self.ground());
		if up {
			for at in from..from + count {
				let row = core::mem::replace(&mut self.rows[at], blank.clone());
				if keeps {
					self.remember(row);
				}
			}
			self.rows[from..=bottom].rotate_left(count);
		} else {
			self.rows[from..=bottom].rotate_right(count);
			self.rows[from..from + count].fill(blank);
		}
	}

	fn here(&self) -> Kept {
		Kept {
			column: self.column,
			row: self.row,
			wrap_next: self.wrap_next,
		}
	}
	fn back(&mut self, kept: Kept) {
		self.go(kept.row, kept.column);
		self.wrap_next = kept.wrap_next && self.modes.wraps();
	}

	/// Move the cells and positions a mode change moves, after `Modes::act`
	/// changed the modes. `shown` is whether the alternate screen shows.
	fn follow(&mut self, change: Set<'_>, shown: &mut bool) {
		match change {
			Set::Alternate(on) if on != *shown => {
				*shown = on;
				self.show_alternate(on);
			}
			Set::Kept(true) => self.kept = self.here(),
			Set::Kept(false) => self.back(self.kept),
			Set::Region(_) => self.go(0, 0),
			Set::Reset => self.reset(),
			Set::Alternate(_) | Set::Wraps(_) | Set::Cursor(_) | Set::Style(_) => {}
		}
	}

	/// Forget every cell and position. The history stays.
	fn reset(&mut self) {
		*self = Self {
			history: core::mem::take(&mut self.history),
			history_cells: self.history_cells,
			..Self::after_trim(self.size, core::mem::take(&mut self.parser), self.modes)
		};
	}

	/// Set the main screen aside, or bring it back.
	fn show_alternate(&mut self, on: bool) {
		if on {
			let rows = alloc::vec![Row::default(); self.rows.len()];
			self.main = Main {
				rows: core::mem::replace(&mut self.rows, rows),
				at: self.here(),
			};
			self.go(0, 0);
		} else {
			let main = core::mem::take(&mut self.main);
			self.rows = main.rows;
			self.back(main.at);
		}
	}

	fn sequence(&mut self, params: &Params, end: u8) {
		let count = params.or(0, 1);
		let (rows, columns) = (self.size.rows, self.size.columns);
		match end {
			b'A' => {
				let top = self.region().0;
				let stop = if self.row >= top { top } else { 0 };
				self.go(self.row.saturating_sub(count).max(stop), self.column);
			}
			b'B' | b'e' => {
				let bottom = self.region().1;
				let stop = if self.row <= bottom { bottom } else { rows - 1 };
				self.go(self.row.saturating_add(count).min(stop), self.column);
			}
			b'C' | b'a' => self.go(self.row, self.column.saturating_add(count)),
			b'D' => self.go(self.row, self.column.saturating_sub(count)),
			b'E' => self.go(self.row.saturating_add(count), 0),
			b'F' => self.go(self.row.saturating_sub(count), 0),
			b'G' | b'`' => self.go(self.row, count - 1),
			b'd' => self.go(count - 1, self.column),
			b'H' | b'f' => self.go(count - 1, params.or(1, 1) - 1),
			b'J' => self.erase_rows(params.or(0, 0)),
			b'K' => self.erase_cells(params.or(0, 0)),
			b'L' | b'M' => {
				let (top, bottom) = self.region();
				if (top..=bottom).contains(&self.row) {
					self.shift(self.row, count, end == b'M', false);
					self.go(self.row, 0);
				}
			}
			b'S' => self.scroll(count, true),
			b'T' => self.scroll(count, false),
			b'@' | b'P' | b'X' => {
				let (at, ground) = (usize::from(self.column), self.ground());
				let (count, columns) = (usize::from(count).min(usize::from(columns) - at), usize::from(columns));
				match end {
					b'@' => self.line().insert(at, count, ground, columns),
					b'P' => self.line().delete(at, count, ground, columns),
					_ => self.erase_span(at, at + count),
				}
				self.wrap_next = false;
			}
			_ => {}
		}
	}

	/// Erase part of the screen: below the cursor, above it, all of it, or
	/// all of it and the history.
	fn erase_rows(&mut self, part: u16) {
		let (at, blank) = (usize::from(self.row), Row::erased(self.ground()));
		match part {
			0 => {
				self.erase_cells(0);
				self.rows[at + 1..].fill(blank);
			}
			1 => {
				self.erase_cells(1);
				self.rows[..at].fill(blank);
			}
			2 | 3 => {
				self.rows.fill(blank);
				if part == 3 {
					self.history.clear();
					self.history_cells = 0;
				}
			}
			_ => {}
		}
	}

	/// Erase part of the cursor's row: after the cursor, before it, or all.
	fn erase_cells(&mut self, part: u16) {
		let (at, columns) = (usize::from(self.column), self.columns());
		match part {
			0 => self.erase_span(at, columns),
			1 => self.erase_span(0, at + 1),
			2 => self.erase_span(0, columns),
			_ => {}
		}
		self.wrap_next = false;
	}

	/// Erase columns `from..to` of the cursor's row on the background in use.
	fn erase_span(&mut self, from: usize, to: usize) {
		let ground = self.ground();
		if to >= self.columns() {
			self.line().erase_rest(from, ground);
		} else {
			self.line().erase(from, to, ground);
		}
	}
}
