//! A terminal as a reader draws it: the screen its bytes make, as lines of
//! styled text. The screen is the only reader of the bytes, so a page draws
//! this and never reads an escape sequence itself.
//!
//! Colors a command numbers past the sixteen a reader themes are resolved to
//! their red, green, and blue here. Inverse is resolved to the two colors it
//! swaps, and hidden text to spaces, so what is drawn needs no rule beyond a
//! color for each of the sixteen.
use super::{Cell, Color, Control, Output, Row, Screen, Status, Style, Terminal};
use crate::fields::lower_hex;
use alloc::{format, string::String, vec::Vec};
use serde::Serialize;

/// A color as a reader paints it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Paint {
	/// The reader's own text color, where inverse puts it behind the text.
	Ink,
	/// The reader's own background, where inverse puts it in the text.
	Paper,
	/// One of the sixteen colors a reader themes.
	Palette(u8),
	/// A color of its own, as `#rrggbb`.
	Rgb(String),
}

/// A mark a run of text carries, as a word.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Mark {
	Bold,
	Dim,
	Italic,
	Underline,
	Struck,
}

impl Mark {
	pub const ALL: [Self; 5] = [Self::Bold, Self::Dim, Self::Italic, Self::Underline, Self::Struck];

	fn style(self) -> u8 {
		match self {
			Self::Bold => Style::BOLD,
			Self::Dim => Style::DIM,
			Self::Italic => Style::ITALIC,
			Self::Underline => Style::UNDERLINE,
			Self::Struck => Style::STRUCK,
		}
	}
}

/// Text drawn one way. No color is the reader's own.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Run {
	pub text: String,
	pub ink: Option<Paint>,
	pub paper: Option<Paint>,
	pub marks: Vec<Mark>,
}

/// One row as it is drawn, up to its last character that shows. `rest`
/// colors every column after the runs.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Line {
	pub runs: Vec<Run>,
	pub rest: Option<Paint>,
}

/// What a reader draws of the output.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Drawn {
	/// The rows that scrolled away, then the screen down to its last row
	/// that shows anything, and how many bytes the source no longer holds.
	/// `printed` says the command wrote anything, so no lines after it means
	/// it cleared its screen rather than never printed.
	Lines { gone: u64, printed: bool, lines: Vec<Line> },
	/// The copy holds none of the output.
	Withheld,
}

/// A terminal as a reader draws it.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Drawing<'a> {
	pub title: &'a str,
	pub command: &'a str,
	pub status: Status,
	pub control: Option<&'a Control>,
	pub output: Drawn,
}

/// Draw `terminal`. A screen at the terminal's size reads every byte held,
/// so this costs one pass over them.
pub fn draw(terminal: &Terminal) -> Drawing<'_> {
	let output = match terminal.output() {
		Output::Withheld => Drawn::Withheld,
		Output::Kept { gone, bytes } => {
			let mut screen = Screen::after_trim(terminal.size(), terminal.prefix.clone(), terminal.modes);
			screen.feed(bytes);
			let history = if screen.alternate() { 0 } else { screen.history().len() };
			let mut lines: Vec<Line> = screen.history().take(history).chain(screen.rows()).map(line).collect();
			while lines
				.last()
				.is_some_and(|line| line.runs.is_empty() && line.rest.is_none())
			{
				lines.pop();
			}
			Drawn::Lines {
				gone: *gone,
				printed: *gone > 0 || !bytes.is_empty(),
				lines,
			}
		}
	};
	Drawing {
		title: terminal.title(),
		command: terminal.command(),
		status: terminal.status(),
		control: terminal.control(),
		output,
	}
}

fn line(row: &Row) -> Line {
	let mut runs: Vec<(Style, String)> = Vec::new();
	for cell in row.cells() {
		let Some(ch) = shown(cell) else {
			continue;
		};
		match runs.last_mut() {
			Some((style, run)) if *style == cell.style => run.push(ch),
			_ => runs.push((cell.style, String::from(ch))),
		}
	}
	// Spaces on the reader's background after the last character that shows
	// draw nothing.
	let rest = paint(row.rest());
	while let Some((style, run)) = runs.last_mut() {
		if paints(*style).1 != rest || style.has(Style::UNDERLINE) || style.has(Style::STRUCK) {
			break;
		}
		let kept = run.trim_end_matches(' ').len();
		run.truncate(kept);
		if !run.is_empty() {
			break;
		}
		runs.pop();
	}
	Line {
		runs: runs.into_iter().map(|(style, text)| run(style, text)).collect(),
		rest,
	}
}

/// What a cell draws: its character, nothing for the second half of a wide
/// one, and a space for each half of hidden text.
fn shown(cell: &Cell) -> Option<char> {
	if cell.style.has(Style::HIDDEN) {
		Some(' ')
	} else {
		(!cell.is_tail()).then_some(cell.ch)
	}
}

fn run(style: Style, text: String) -> Run {
	let (ink, paper) = paints(style);
	Run {
		text,
		ink,
		paper,
		marks: Mark::ALL.into_iter().filter(|mark| style.has(mark.style())).collect(),
	}
}

/// The text's color and the one behind it, swapped for inverse.
fn paints(style: Style) -> (Option<Paint>, Option<Paint>) {
	let ink = paint(style.foreground);
	let paper = paint(style.background);
	if style.has(Style::INVERSE) {
		(Some(paper.unwrap_or(Paint::Paper)), Some(ink.unwrap_or(Paint::Ink)))
	} else {
		(ink, paper)
	}
}

fn paint(color: Color) -> Option<Paint> {
	let (red, green, blue) = match color {
		Color::Default => return None,
		Color::Indexed(index) if index < 16 => return Some(Paint::Palette(index)),
		// A cube of six levels for each of red, green, and blue.
		Color::Indexed(index @ 16..=231) => {
			let at = index - 16;
			(cube(at / 36), cube(at / 6 % 6), cube(at % 6))
		}
		// Twenty-four grays from near black to near white.
		Color::Indexed(index) => {
			let gray = 8 + 10 * (index - 232);
			(gray, gray, gray)
		}
		Color::Rgb(red, green, blue) => (red, green, blue),
	};
	Some(Paint::Rgb(format!("#{}", lower_hex(&[red, green, blue]))))
}

fn cube(level: u8) -> u8 {
	if level == 0 { 0 } else { 55 + 40 * level }
}

#[cfg(test)]
mod tests;
