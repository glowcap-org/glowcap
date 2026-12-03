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
use super::{
	Refusal, Size,
	parse::{Action, Params, Parser},
	row::{Color, Row, Style},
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

/// A cursor a command asked to keep: where it is, the style it writes in,
/// and whether its row is full.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct Kept {
	column: u16,
	row: u16,
	style: Style,
	wrap_next: bool,
}

impl Kept {
	/// Follow a resize that took `over` rows from the top.
	fn fit(&mut self, size: Size, over: usize) {
		self.row = self.row.saturating_sub(over as u16).min(size.rows - 1);
		self.column = self.column.min(size.columns - 1);
		self.wrap_next = false;
	}
}

/// The main screen, set aside while the alternate one shows.
#[derive(Clone, Debug, PartialEq, Eq)]
struct Main {
	rows: Vec<Row>,
	at: Kept,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Screen {
	size: Size,
	parser: Parser,
	rows: Vec<Row>,
	/// Present while the alternate screen shows.
	main: Option<Main>,
	history: VecDeque<Row>,
	history_cells: usize,
	column: u16,
	row: u16,
	/// The last column is written and the next character starts a new row.
	wrap_next: bool,
	style: Style,
	kept: Kept,
	/// The first and last rows of the region that scrolls.
	top: u16,
	bottom: u16,
	wraps: bool,
	cursor_visible: bool,
}

impl Screen {
	pub fn new(size: Size) -> Result<Self, Refusal> {
		size.check()?;
		Ok(Self::empty(size))
	}
	/// A screen nothing was written to, at a size already checked.
	pub(super) fn empty(size: Size) -> Self {
		Self::after_trim(size, Parser::default())
	}

	pub(super) fn after_trim(size: Size, parser: Parser) -> Self {
		Self {
			size,
			parser,
			rows: alloc::vec![Row::default(); usize::from(size.rows)],
			main: None,
			history: VecDeque::new(),
			history_cells: 0,
			column: 0,
			row: 0,
			wrap_next: false,
			style: Style::default(),
			kept: Kept::default(),
			top: 0,
			bottom: size.rows - 1,
			wraps: true,
			cursor_visible: true,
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
			visible: self.cursor_visible,
		}
	}
	/// Whether a full-screen program has the screen, which has no history.
	pub fn alternate(&self) -> bool {
		self.main.is_some()
	}

	/// Read more of the command's output.
	pub fn feed(&mut self, bytes: &[u8]) {
		let mut parser = core::mem::take(&mut self.parser);
		for byte in bytes {
			parser.advance(*byte, &mut |action| self.act(action));
		}
		self.parser = parser;
	}

	/// Take a new size. Rows that no longer fit leave from the top into the
	/// history, and cells that no longer fit are cut. Nothing reflows.
	pub fn resize(&mut self, size: Size) -> Result<(), Refusal> {
		size.check()?;
		let (rows, columns) = (usize::from(size.rows), usize::from(size.columns));
		// Blank rows below the cursor go first, then rows from the top.
		while self.rows.len() > rows && self.rows.len() - 1 > usize::from(self.row) {
			if self.rows.last().is_some_and(|row| !row.cells().is_empty()) {
				break;
			}
			self.rows.pop();
		}
		let over = self.rows.len().saturating_sub(rows);
		let mut left: Vec<Row> = self.rows.drain(..over).collect();
		self.row = self.row.saturating_sub(over as u16).min(size.rows - 1);
		self.rows.resize(rows, Row::default());
		if let Some(main) = &mut self.main {
			let over = main.rows.len().saturating_sub(rows);
			left = main.rows.drain(..over).collect();
			main.rows.resize(rows, Row::default());
			main.at.fit(size, over);
		}
		left.into_iter().for_each(|row| self.remember(row));
		let grids = self.main.iter_mut().map(|main| &mut main.rows);
		for row in grids.chain([&mut self.rows]).flatten() {
			row.cut(columns);
		}
		self.size = size;
		self.column = self.column.min(size.columns - 1);
		self.kept.fit(size, over);
		self.wrap_next = false;
		(self.top, self.bottom) = (0, size.rows - 1);
		Ok(())
	}

	fn columns(&self) -> usize {
		usize::from(self.size.columns)
	}
	fn line(&mut self) -> &mut Row {
		&mut self.rows[usize::from(self.row)]
	}
	/// The background an erase leaves: the one in use.
	fn ground(&self) -> Color {
		self.style.background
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
		match action {
			Action::Print(ch) => self.print(ch),
			Action::Control(0x08) => self.go(self.row, self.column.saturating_sub(1)),
			Action::Control(0x09) => self.go(self.row, (self.column / 8 + 1) * 8),
			Action::Control(0x0A..=0x0C) => self.line_feed(),
			Action::Control(0x0D) => self.go(self.row, 0),
			Action::Control(_) => {}
			Action::Escape(b'7') => self.keep(),
			Action::Escape(b'8') => self.restore(),
			Action::Escape(b'D') => self.line_feed(),
			Action::Escape(b'E') => {
				self.go(self.row, 0);
				self.line_feed();
			}
			Action::Escape(b'M') => self.reverse_line_feed(),
			Action::Escape(b'c') => self.reset(),
			Action::Escape(_) => {}
			Action::Sequence { marker: 0, params, end } => self.sequence(&params, end),
			Action::Sequence {
				marker: b'?',
				params,
				end: end @ (b'h' | b'l'),
			} => {
				for at in 0..params.len() {
					self.mode(params.or(at, 0), end == b'h');
				}
			}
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
		if self.wrap_next || usize::from(self.column) + span > columns {
			if self.wraps {
				self.line().wrap();
				self.column = 0;
				self.line_feed();
			} else {
				self.column = (columns - span) as u16;
			}
		}
		let (at, style) = (usize::from(self.column), self.style);
		self.line().put(at, ch, style, wide);
		self.wrap_next = self.wraps && at + span >= columns;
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
		if self.row == self.bottom {
			self.scroll(1, true);
		} else if self.row + 1 < self.size.rows {
			self.row += 1;
		}
	}
	fn reverse_line_feed(&mut self) {
		self.wrap_next = false;
		if self.row == self.top {
			self.scroll(1, false);
		} else {
			self.row = self.row.saturating_sub(1);
		}
	}

	/// Scroll the region. Text that scrolls off the top of the main screen is
	/// kept in the history.
	fn scroll(&mut self, count: u16, up: bool) {
		let keeps = up && self.top == 0 && self.main.is_none();
		self.shift(self.top, count, up, keeps);
	}

	/// Move the rows from `from` to the bottom of the region `count` rows up
	/// or down, leaving blank rows where they were.
	fn shift(&mut self, from: u16, count: u16, up: bool, keeps: bool) {
		let (from, bottom) = (usize::from(from), usize::from(self.bottom));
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
			style: self.style,
			wrap_next: self.wrap_next,
		}
	}
	fn back(&mut self, kept: Kept) {
		self.style = kept.style;
		self.go(kept.row, kept.column);
		self.wrap_next = kept.wrap_next && self.wraps;
	}
	fn keep(&mut self) {
		self.kept = self.here();
	}
	fn restore(&mut self) {
		self.back(self.kept);
	}

	/// Forget everything a command set. The history stays.
	fn reset(&mut self) {
		*self = Self {
			history: core::mem::take(&mut self.history),
			history_cells: self.history_cells,
			..Self::empty(self.size)
		};
	}

	fn mode(&mut self, mode: u16, on: bool) {
		match mode {
			7 => self.wraps = on,
			25 => self.cursor_visible = on,
			47 | 1047 | 1049 => self.show_alternate(on),
			1048 if on => self.keep(),
			1048 => self.restore(),
			_ => {}
		}
	}

	fn show_alternate(&mut self, on: bool) {
		if on && self.main.is_none() {
			let rows = alloc::vec![Row::default(); self.rows.len()];
			self.main = Some(Main {
				rows: core::mem::replace(&mut self.rows, rows),
				at: self.here(),
			});
			self.go(0, 0);
		} else if !on && let Some(main) = self.main.take() {
			self.rows = main.rows;
			self.back(main.at);
		} else {
			return;
		}
		(self.top, self.bottom) = (0, self.size.rows - 1);
	}

	fn sequence(&mut self, params: &Params, end: u8) {
		let count = params.or(0, 1);
		let (rows, columns) = (self.size.rows, self.size.columns);
		match end {
			b'A' => {
				let stop = if self.row >= self.top { self.top } else { 0 };
				self.go(self.row.saturating_sub(count).max(stop), self.column);
			}
			b'B' | b'e' => {
				let stop = if self.row <= self.bottom { self.bottom } else { rows - 1 };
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
				if (self.top..=self.bottom).contains(&self.row) {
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
			b'm' => self.style.select(params),
			b'r' => {
				let (top, bottom) = (count - 1, params.or(1, rows).min(rows) - 1);
				(self.top, self.bottom) = if top < bottom { (top, bottom) } else { (0, rows - 1) };
				self.go(0, 0);
			}
			b's' => self.keep(),
			b'u' => self.restore(),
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
