//! What a reader draws of a terminal: runs of one style, colors a theme can
//! follow, and nothing past the last character that shows.
use super::*;
use crate::live::{
	Depth, Detail, Live,
	fixtures::{self, follow},
	terminal::{Change, Size},
};
use alloc::{string::ToString, vec, vec::Vec};

fn written(bytes: &[u8]) -> Terminal {
	let mut terminal = fixtures::terminal(1);
	terminal.apply(Change::Write(bytes.to_vec())).unwrap();
	terminal
}

fn lines(terminal: &Terminal) -> Vec<Line> {
	match draw(terminal).output {
		Drawn::Lines { lines, .. } => lines,
		Drawn::Withheld => panic!("the copy holds the output"),
	}
}

fn plain(text: &str) -> Run {
	Run {
		text: text.to_string(),
		ink: None,
		paper: None,
		marks: Vec::new(),
	}
}

#[test]
fn a_drawing_is_the_screen_down_to_the_last_row_that_shows() {
	let drawn = lines(&written(b"running 2 tests   \r\n\x1b[1;32mok\x1b[0m done\r\n\r\n"));
	assert_eq!(drawn.len(), 2);
	assert_eq!(drawn[0].runs, vec![plain("running 2 tests")]);
	let ok = Run {
		text: "ok".to_string(),
		ink: Some(Paint::Palette(2)),
		paper: None,
		marks: vec![Mark::Bold],
	};
	assert_eq!(drawn[1].runs, vec![ok, plain(" done")]);
	assert_eq!(drawn[1].rest, None);
}

#[test]
fn colors_past_the_themed_sixteen_are_their_own() {
	let drawn = lines(&written(b"\x1b[38;5;196ma\x1b[38;5;244mb\x1b[38;2;1;2;3mc\x1b[0m"));
	let inks: Vec<_> = drawn[0].runs.iter().map(|run| run.ink.clone()).collect();
	assert_eq!(
		inks,
		vec![
			Some(Paint::Rgb("#ff0000".into())),
			Some(Paint::Rgb("#808080".into())),
			Some(Paint::Rgb("#010203".into())),
		]
	);
}

#[test]
fn inverse_swaps_the_colors_and_hidden_text_is_spaces() {
	let drawn = lines(&written(b"\x1b[7mon\x1b[0m \x1b[8msecret\x1b[0m!"));
	let runs = &drawn[0].runs;
	assert_eq!(
		(runs[0].ink.clone(), runs[0].paper.clone()),
		(Some(Paint::Paper), Some(Paint::Ink))
	);
	let text: Vec<_> = runs.iter().map(|run| run.text.as_str()).collect();
	assert_eq!(text, vec!["on", " ", "      ", "!"]);
}

#[test]
fn a_colored_background_still_shows_past_the_text() {
	let drawn = lines(&written(b"\x1b[41mred  \x1b[0m\r\n\x1b[44m\x1b[2K\x1b[0m"));
	assert_eq!(drawn[0].runs[0].text, "red  ");
	assert_eq!(
		(drawn[1].runs.len(), drawn[1].rest.clone()),
		(0, Some(Paint::Palette(4)))
	);
}

#[test]
fn a_copy_without_the_output_draws_none() {
	let terminal = written(b"secret\r\n");
	let brief = terminal.shown(&follow(Detail::Full, &["operate"], Depth::Brief));
	let drawing = draw(&brief);
	assert_eq!(
		(drawing.title, drawing.command, drawing.output),
		("tests", "cargo test", Drawn::Withheld)
	);
	assert_eq!(
		draw(&Terminal::new("idle".into(), "sleep 9".into(), Size::DEFAULT, None).unwrap()).output,
		Drawn::Lines {
			gone: 0,
			printed: false,
			lines: Vec::new(),
		}
	);
}

#[test]
fn a_cleared_screen_still_says_the_command_printed() {
	let cleared = written(b"building\r\n\x1b[2J\x1b[3J\x1b[H");
	assert_eq!(
		draw(&cleared).output,
		Drawn::Lines {
			gone: 0,
			printed: true,
			lines: Vec::new(),
		}
	);
}

#[test]
fn default_paper_clears_an_explicit_cell_over_colored_rest() {
	let output = lines(&written(b"\x1b[44m\x1b[2K\x1b[0m\x1b[X"));
	assert_eq!(
		output[0],
		Line {
			runs: vec![plain(" ")],
			rest: Some(Paint::Palette(4))
		}
	);
}

#[test]
fn the_alternate_screen_omits_main_history_until_it_leaves() {
	let mut terminal = Terminal::new("test".into(), "test".into(), Size { columns: 20, rows: 2 }, None).unwrap();
	terminal
		.apply(Change::Write(
			b"history\r\nmain\r\nbottom\x1b[?1049hfull screen".to_vec(),
		))
		.unwrap();
	assert_eq!(lines(&terminal)[0].runs, vec![plain("full screen")]);
	terminal.apply(Change::Write(b"\x1b[?1049l".to_vec())).unwrap();
	assert_eq!(lines(&terminal)[0].runs, vec![plain("history")]);
}

#[test]
fn a_trim_inside_a_terminal_string_keeps_its_remainder_hidden() {
	let prefix = b"hello\r\n\x1b]0;long title";
	let mut bytes = prefix.to_vec();
	bytes.extend_from_slice(b" continued\n\x07rest");
	let mut terminal = written(&bytes);
	terminal.apply(Change::Trim(prefix.len() as u32)).unwrap();
	assert_eq!(lines(&terminal)[0].runs, vec![plain("rest")]);

	let restored: Terminal = serde_json::from_str(&serde_json::to_string(&terminal).unwrap()).unwrap();
	assert_eq!(lines(&restored), lines(&terminal));
}

#[test]
fn a_wire_checkpoint_keeps_only_the_active_escape() {
	let cut = |discarded: &str| {
		let prefix = format!("{discarded}\x1b]0;title");
		let mut terminal = written(format!("{prefix} tail\x07output").as_bytes());
		terminal.apply(Change::Trim(prefix.len() as u32)).unwrap();
		terminal
	};
	let former = cut("é\x1b[99;18\x18");
	let latter = cut("ø\x1b[10;12\x18");
	assert_eq!(former, latter);
	let wire = serde_json::to_value(&former).unwrap();
	let mut checkpoint = wire.clone();
	checkpoint["prefix"]["owed"] = 1.into();
	let invalid: Terminal = serde_json::from_value(checkpoint).unwrap();
	assert_eq!(invalid.check(), Err(super::super::Refusal::Prefix));
	assert_eq!(lines(&former)[0].runs, vec![plain("output")]);

	let cut_sequence = |prefix: &str| {
		let mut terminal = written(format!("{prefix}moutput").as_bytes());
		terminal.apply(Change::Trim(prefix.len() as u32)).unwrap();
		terminal
	};
	let dropped = cut_sequence("\x1b[33; !");
	assert_eq!(dropped, cut_sequence("\x1b[42; !"));
	assert_eq!(lines(&dropped)[0].runs, vec![plain("output")]);
}

#[test]
fn a_trim_keeps_a_full_screen_program_on_its_screen() {
	let prefix = b"history\r\n\x1b[?1049h\x1b[?25l\x1b[1m";
	let mut bytes = prefix.to_vec();
	bytes.extend_from_slice(b"frame");
	let mut terminal = written(&bytes);
	terminal.apply(Change::Trim(prefix.len() as u32)).unwrap();
	let drawn = lines(&terminal);
	assert_eq!(drawn.len(), 1, "the alternate screen has no history");
	assert_eq!(drawn[0].runs[0].text, "frame");
	assert_eq!(drawn[0].runs[0].marks, vec![Mark::Bold]);
	let restored: Terminal = serde_json::from_str(&serde_json::to_string(&terminal).unwrap()).unwrap();
	assert_eq!(restored, terminal);
	let mut held = serde_json::to_value(&terminal).unwrap();
	held["modes"]["style"]["marks"] = 255.into();
	let invalid: Terminal = serde_json::from_value(held).unwrap();
	assert_eq!(invalid.check(), Err(super::super::Refusal::Prefix));
}
