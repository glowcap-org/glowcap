//! The terminal kind's words for the page's schema, and the states a
//! follower holds, made by the kind's own code.
use super::{HEADER, tuple};
use rooms_application::{
	live::{
		Control, Controls, Depth, Detail, Follow, Held, Live, Share,
		terminal::{
			self, Change, MAX_COLUMNS, MAX_HISTORY_ROWS, MAX_ROWS, Size, Status, Terminal,
			drawing::{Drawn, Mark, Paint},
		},
	},
	word::Word,
};
use serde::Serialize;
use serde_json::{Value, json};
use std::fmt::Write;

/// The word serde writes for `value`: a bare word, or the one key of an
/// object that carries a value beside it.
fn word_of(value: impl Serialize) -> Result<String, String> {
	match serde_json::to_value(value).map_err(|e| format!("a terminal word: {e}"))? {
		Value::String(word) => Ok(word),
		Value::Object(object) if object.len() == 1 => object
			.keys()
			.next()
			.cloned()
			.ok_or_else(|| "an object of one key has its key".to_owned()),
		other => Err(format!("{other} is not a word")),
	}
}

fn words_of(values: impl IntoIterator<Item = impl Serialize>) -> Result<Vec<String>, String> {
	values.into_iter().map(word_of).collect()
}

/// The words, as lines of `application_data.ts`.
pub fn words(text: &mut String) -> Result<(), String> {
	let _ = writeln!(text, "export const TERMINAL_KIND = {};", json!(terminal::KIND));
	let _ = writeln!(text, "export const TERMINAL_STOP_VERB = {};", json!(terminal::STOP));
	let _ = writeln!(text, "export const TERMINAL_INPUT_VERB = {};", json!(terminal::INPUT));
	tuple(
		text,
		"TERMINAL_STATUS_WORDS",
		words_of([Status::Running, Status::Stopped, Status::Lost])?,
	);
	let _ = writeln!(
		text,
		"export const TERMINAL_EXITED_WORD = {};",
		json!(word_of(Status::Exited(0))?)
	);
	for (name, value) in [
		("TERMINAL_MAX_ROWS", usize::from(MAX_ROWS)),
		("TERMINAL_MAX_COLUMNS", usize::from(MAX_COLUMNS)),
		("TERMINAL_MAX_HISTORY_ROWS", MAX_HISTORY_ROWS),
	] {
		let _ = writeln!(text, "export const {name} = {value};");
	}
	tuple(text, "TERMINAL_MARKS", words_of(Mark::ALL)?);
	tuple(text, "TERMINAL_PAINT_WORDS", words_of([Paint::Ink, Paint::Paper])?);
	let _ = writeln!(
		text,
		"export const TERMINAL_PALETTE_WORD = {};",
		json!(word_of(Paint::Palette(0))?)
	);
	let _ = writeln!(
		text,
		"export const TERMINAL_RGB_WORD = {};",
		json!(word_of(Paint::Rgb(String::new()))?)
	);
	let lines = Drawn::Lines {
		gone: 0,
		printed: false,
		lines: Vec::new(),
	};
	let _ = writeln!(text, "export const TERMINAL_LINES_WORD = {};", json!(word_of(lines)?));
	let _ = writeln!(
		text,
		"export const TERMINAL_WITHHELD_WORD = {};",
		json!(word_of(Drawn::Withheld)?)
	);
	Ok(())
}

/// What the sample command prints: a build, then tests, one of them failing.
const PRINTED: &[&[u8]] = &[
	b"   Compiling rooms v0.1.10\r\n",
	b"    Finished `test` profile in 4.2s\r\n",
	b"     Running unittests src/lib.rs\r\n\r\n",
	b"running 3 tests\r\n",
	b"test a_line_reads_back ... \x1b[32mok\x1b[0m\r\n",
	b"test a_command_keeps_its_place ... \x1b[32mok\x1b[0m\r\n",
	b"test a_command_outlives_its_turn ... \x1b[1;31mFAILED\x1b[0m\r\n\r\n",
	b"test result: \x1b[31mFAILED\x1b[0m. 2 passed; 1 failed; finished in \x1b[2m0.41s\x1b[0m\r\n",
];

/// A terminal that printed and then cleared its screen and scrollback.
fn cleared() -> Result<Terminal, String> {
	let mut sample = built(None, false)?;
	sample
		.apply(Change::Write(b"\x1b[2J\x1b[3J\x1b[H".to_vec()))
		.map_err(|refusal| format!("the sample terminal: {refusal}"))?;
	Ok(sample)
}

fn built(end: Option<Status>, trimmed: bool) -> Result<Terminal, String> {
	built_from(PRINTED, end, trimmed)
}

/// A terminal whose command printed nothing.
fn silent(end: Option<Status>) -> Result<Terminal, String> {
	built_from(&[], end, false)
}

fn built_from(printed: &[&[u8]], end: Option<Status>, trimmed: bool) -> Result<Terminal, String> {
	let refuse = |refusal: terminal::Refusal| format!("the sample terminal: {refusal}");
	let control = Control {
		word: Word::new("operate").ok_or("operate is a word")?,
		reference: Held(1),
	};
	let mut sample = Terminal::new(
		"tests".into(),
		"cargo test --workspace".into(),
		Size::DEFAULT,
		Some(control),
	)
	.map_err(refuse)?;
	for bytes in printed {
		sample.apply(Change::Write(bytes.to_vec())).map_err(refuse)?;
	}
	if trimmed {
		sample.apply(Change::Trim(PRINTED[0].len() as u32)).map_err(refuse)?;
	}
	if let Some(status) = end {
		sample.apply(Change::End(status)).map_err(refuse)?;
	}
	Ok(sample)
}

fn follow(detail: Detail, depth: Depth) -> Result<Follow, String> {
	let operate = Word::new("operate").ok_or("operate is a word")?;
	Ok(Follow {
		share: Share {
			detail,
			controls: Controls::new([operate]).ok_or("the sample share's control words")?,
		},
		depth,
	})
}

/// The states a follower holds, as `lib/generated/terminal_sample.ts`.
pub fn samples() -> Result<String, String> {
	let brief = follow(Detail::Full, Depth::Brief)?;
	let whole = follow(Detail::Full, Depth::Whole)?;
	let mut text = format!("// {HEADER}\n");
	let mut written: Vec<(&str, String)> = Vec::new();
	for (name, said, sample, follow) in [
		(
			"TERMINAL_RUNNING_BRIEF",
			"A running command at brief depth, under a share that includes its stop.",
			built(None, false)?,
			&brief,
		),
		(
			"TERMINAL_RUNNING_WHOLE",
			"The same command at whole depth under a full share.",
			built(None, false)?,
			&whole,
		),
		(
			"TERMINAL_OUTLINE_WHOLE",
			"The same command at whole depth under an outline share, which shows none of its output.",
			built(None, false)?,
			&follow(Detail::Outline, Depth::Whole)?,
		),
		(
			"TERMINAL_EXITED_BRIEF",
			"A command that exited with 0.",
			built(Some(Status::Exited(0)), false)?,
			&brief,
		),
		(
			"TERMINAL_FAILED_BRIEF",
			"A command that exited with 101.",
			built(Some(Status::Exited(101)), false)?,
			&brief,
		),
		(
			"TERMINAL_STOPPED_BRIEF",
			"A command a reader stopped.",
			built(Some(Status::Stopped), false)?,
			&brief,
		),
		(
			"TERMINAL_LOST_BRIEF",
			"A command whose terminal went away without saying how it ended.",
			built(Some(Status::Lost), false)?,
			&brief,
		),
		(
			"TERMINAL_CLEARED_WHOLE",
			"A running command that cleared its screen, at whole depth.",
			cleared()?,
			&whole,
		),
		(
			"TERMINAL_SILENT_WHOLE",
			"A running command that has printed nothing yet, at whole depth.",
			silent(None)?,
			&whole,
		),
		(
			"TERMINAL_SILENT_EXITED_WHOLE",
			"A command that exited with 0 having printed nothing, at whole depth.",
			silent(Some(Status::Exited(0)))?,
			&whole,
		),
		(
			"TERMINAL_FAILED_WHOLE",
			"A command that exited with 101, at whole depth, after the source gave up its first line.",
			built(Some(Status::Exited(101)), true)?,
			&whole,
		),
	] {
		let state = serde_json::to_string(&sample.shown(follow)).map_err(|e| format!("the sample state: {e}"))?;
		// Shares of one command can show the same state, which is written once.
		let value = match written.iter().find(|(_, earlier)| *earlier == state) {
			Some((earlier, _)) => (*earlier).to_owned(),
			None => json!(state).to_string(),
		};
		let _ = writeln!(text, "/** {said} */\nexport const {name} = {value};");
		written.push((name, state));
	}
	Ok(text)
}
