//! A terminal's cells: a character, how it is drawn, and the row it sits in.
use super::{parse::Params, width};
use alloc::{string::String, vec::Vec};
use serde::{Deserialize, Serialize};

/// A color a command chose, or the reader's own default.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Color {
	#[default]
	Default,
	/// One of the 256 colors a terminal numbers.
	Indexed(u8),
	Rgb(u8, u8, u8),
}

/// How a cell is drawn.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Style {
	pub foreground: Color,
	pub background: Color,
	marks: u8,
}

impl Style {
	pub const BOLD: u8 = 1;
	pub const DIM: u8 = 1 << 1;
	pub const ITALIC: u8 = 1 << 2;
	pub const UNDERLINE: u8 = 1 << 3;
	pub const INVERSE: u8 = 1 << 4;
	pub const HIDDEN: u8 = 1 << 5;
	pub const STRUCK: u8 = 1 << 6;

	/// Whether the style carries `mark`, one of the constants above.
	pub fn has(self, mark: u8) -> bool {
		self.marks & mark != 0
	}
	/// Whether it carries only the marks above.
	pub(super) fn valid(self) -> bool {
		self.marks < 1 << 7
	}
	fn mark(&mut self, mark: u8, on: bool) {
		self.marks = if on { self.marks | mark } else { self.marks & !mark };
	}

	/// Apply one select-graphic-rendition sequence. It stops at the first
	/// color it cannot read, so the numbers of a broken color are never
	/// taken for marks.
	pub(super) fn select(&mut self, params: &Params) {
		if params.len() == 0 {
			*self = Self::default();
		}
		let mut at = 0;
		while let Some(code) = params.at(at) {
			match code {
				0 => *self = Self::default(),
				1 => self.mark(Self::BOLD, true),
				2 => self.mark(Self::DIM, true),
				3 => self.mark(Self::ITALIC, true),
				// A joined zero is the form that turns an underline off.
				4 => {
					let off = params.joined(at + 1) && params.at(at + 1) == Some(0);
					self.mark(Self::UNDERLINE, !off);
				}
				7 => self.mark(Self::INVERSE, true),
				8 => self.mark(Self::HIDDEN, true),
				9 => self.mark(Self::STRUCK, true),
				21 => self.mark(Self::UNDERLINE, true),
				22 => self.mark(Self::BOLD | Self::DIM, false),
				23 => self.mark(Self::ITALIC, false),
				24 => self.mark(Self::UNDERLINE, false),
				27 => self.mark(Self::INVERSE, false),
				28 => self.mark(Self::HIDDEN, false),
				29 => self.mark(Self::STRUCK, false),
				30..=37 => self.foreground = Color::Indexed((code - 30) as u8),
				39 => self.foreground = Color::Default,
				40..=47 => self.background = Color::Indexed((code - 40) as u8),
				49 => self.background = Color::Default,
				90..=97 => self.foreground = Color::Indexed((code - 90 + 8) as u8),
				100..=107 => self.background = Color::Indexed((code - 100 + 8) as u8),
				// 58 colors an underline, which no cell here carries.
				38 | 48 | 58 => {
					let Some(color) = chosen(params, &mut at) else { return };
					match code {
						38 => self.foreground = color,
						48 => self.background = color,
						_ => {}
					}
				}
				_ => {}
			}
			at += 1;
			while params.joined(at) {
				at += 1;
			}
		}
	}
}

/// The color named after position `at`, which it moves to the color's last
/// number. A color is `5` and an index, or `2` and red, green, and blue. The
/// form joined by colons may name a color space first, which is skipped.
fn chosen(params: &Params, at: &mut usize) -> Option<Color> {
	let byte = |at| params.at(at).map(|value: u16| value.min(255) as u8);
	match params.at(*at + 1)? {
		5 => {
			*at += 2;
			Some(Color::Indexed(byte(*at)?))
		}
		2 => {
			let joined = (*at + 1..).take_while(|at| params.joined(*at)).count();
			let red = *at + if joined >= 5 { 3 } else { 2 };
			*at = red + 2;
			Some(Color::Rgb(byte(red)?, byte(red + 1)?, byte(red + 2)?))
		}
		_ => None,
	}
}

/// One cell of the grid.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Cell {
	/// The character, or `Cell::TAIL` in the second cell of a wide one.
	pub ch: char,
	pub style: Style,
}

impl Cell {
	/// What the second cell of a two-cell character holds.
	pub const TAIL: char = '\0';
	/// A cell nothing was written to.
	pub const BLANK: Self = Self {
		ch: ' ',
		style: Style {
			foreground: Color::Default,
			background: Color::Default,
			marks: 0,
		},
	};

	/// A space on `background`, the cell an erase leaves.
	pub(super) fn space(background: Color) -> Self {
		let mut cell = Self::BLANK;
		cell.style.background = background;
		cell
	}
	pub fn is_tail(&self) -> bool {
		self.ch == Self::TAIL
	}
	fn is_wide(&self) -> bool {
		width::cells(self.ch) == 2
	}
}

/// One row. It holds cells up to the last one written, and every column
/// after that is a space on the `rest` background, however wide the row is
/// drawn. An erased row therefore holds no cells, whatever color it was
/// erased on.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Row {
	cells: Vec<Cell>,
	rest: Color,
	wrapped: bool,
}

impl Row {
	pub fn cells(&self) -> &[Cell] {
		&self.cells
	}
	/// The background of every column after the cells held.
	pub fn rest(&self) -> Color {
		self.rest
	}
	/// Whether the row filled and its text runs on into the next row.
	pub fn wrapped(&self) -> bool {
		self.wrapped
	}
	/// The row's characters, as far as the last cell written.
	pub fn text(&self) -> String {
		self.cells
			.iter()
			.filter(|cell| !cell.is_tail())
			.map(|cell| cell.ch)
			.collect()
	}

	/// A row with nothing on it but `background`.
	pub(super) fn erased(background: Color) -> Self {
		Self {
			rest: background,
			..Self::default()
		}
	}
	pub(super) fn wrap(&mut self) {
		self.wrapped = true;
	}
	/// Give back the room the row's cells no longer use, before it is kept
	/// somewhere that counts its cells.
	pub(super) fn shrink(&mut self) {
		self.cells.shrink_to_fit();
	}

	/// How many cells the row has room for, which a test holds to its count.
	#[cfg(test)]
	pub(super) fn room(&self) -> usize {
		self.cells.capacity()
	}

	/// Make `from..to` safe to overwrite: a wide character with one cell in
	/// the range and one outside becomes a blank outside it.
	fn open(&mut self, from: usize, to: usize) {
		if from > 0 && self.cells.get(from).is_some_and(Cell::is_tail) {
			self.cells[from - 1].ch = ' ';
		}
		if to > from && self.cells.get(to).is_some_and(Cell::is_tail) {
			self.cells[to].ch = ' ';
		}
	}
	/// Hold cells up to `len`, so the columns before it can be written.
	fn reach(&mut self, len: usize) {
		if self.cells.len() < len {
			self.cells.resize(len, Cell::space(self.rest));
		}
	}
	/// Drop the cells at the end that say only what `rest` already does.
	fn trim(&mut self) {
		let rest = Cell::space(self.rest);
		while self.cells.last() == Some(&rest) {
			self.cells.pop();
		}
	}

	/// Write `ch` at `at` in one cell, or in two when `wide`.
	pub(super) fn put(&mut self, at: usize, ch: char, style: Style, wide: bool) {
		let end = at + 1 + usize::from(wide);
		self.open(at, end);
		self.reach(end);
		self.cells[at] = Cell { ch, style };
		if wide {
			self.cells[at + 1] = Cell { ch: Cell::TAIL, style };
		}
	}

	/// Erase the cells in `from..to` to spaces on `background`, where `to`
	/// is short of the row's end.
	pub(super) fn erase(&mut self, from: usize, to: usize, background: Color) {
		self.open(from, to);
		if background == self.rest && to >= self.cells.len() {
			self.cells.truncate(from);
		} else {
			self.reach(to);
			self.cells[from..to].fill(Cell::space(background));
		}
		self.trim();
	}

	/// Erase from `from` to the end of the row on `background`. This writes
	/// no cell, so erasing a whole row costs the same at any width. A row
	/// whose last column was erased or moved no longer runs on into the
	/// next one.
	pub(super) fn erase_rest(&mut self, from: usize, background: Color) {
		self.open(from, from);
		if background != self.rest {
			self.reach(from);
		}
		self.cells.truncate(from);
		self.rest = background;
		self.wrapped = false;
		self.trim();
	}

	/// Open `count` spaces on `background` at `at`, pushing the rest right
	/// and off the end of a row `columns` wide.
	pub(super) fn insert(&mut self, at: usize, count: usize, background: Color, columns: usize) {
		self.wrapped = false;
		if at >= self.cells.len() && background == self.rest {
			return;
		}
		self.reach(at);
		self.open(at, at);
		if let Some(cell) = self.cells.get_mut(at).filter(|cell| cell.is_tail()) {
			cell.ch = ' ';
		}
		self.cells
			.splice(at..at, core::iter::repeat_n(Cell::space(background), count));
		self.cut(columns);
	}

	/// Remove `count` cells at `at`, pulling the rest left and leaving
	/// spaces on `background` at the end of a row `columns` wide.
	pub(super) fn delete(&mut self, at: usize, count: usize, background: Color, columns: usize) {
		self.wrapped = false;
		let end = (at + count).min(self.cells.len());
		if at < end {
			self.open(at, end);
			self.cells.drain(at..end);
		}
		if background != self.rest {
			self.reach(columns.saturating_sub(count));
			self.cells.resize(columns, Cell::space(background));
		}
		self.trim();
	}

	/// Keep the first `columns` cells. A wide character cut in half goes.
	pub(super) fn cut(&mut self, columns: usize) {
		if self.cells.len() > columns {
			self.cells.truncate(columns);
			if let Some(last) = self.cells.last_mut().filter(|last| last.is_wide()) {
				last.ch = ' ';
			}
		}
		self.trim();
	}
}
