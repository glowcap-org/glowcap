//! The terminal kind's rules, its laws under generated changes, and the
//! screen under bytes nobody chose.
use super::*;
use crate::live::{
	Depth, Detail, Held, Sent, Snapshot, Source,
	fixtures::{self, controls, follow, word},
	laws::{self, Dice},
};
use alloc::{vec, vec::Vec};

type Tty = Terminal;

fn control(reference: u32) -> Option<Control> {
	fixtures::control("operate", reference)
}
fn terminal() -> Tty {
	fixtures::terminal(1)
}
fn size(columns: u16, rows: u16) -> Size {
	Size { columns, rows }
}

#[test]
fn a_terminal_keeps_what_the_command_wrote_and_how_it_ended() {
	let mut tty = terminal();
	tty.apply(Change::Write(b"running 2 tests\r\n".to_vec())).unwrap();
	tty.apply(Change::Write(b"\x1b[32mok\x1b[0m\r\n".to_vec())).unwrap();
	tty.apply(Change::Resize(size(120, 40))).unwrap();
	assert_eq!(tty.bytes(), b"running 2 tests\r\n\x1b[32mok\x1b[0m\r\n");
	assert_eq!((tty.size(), tty.gone()), (size(120, 40), 0));
	tty.apply(Change::Trim(17)).unwrap();
	assert_eq!((tty.bytes(), tty.gone()), (&b"\x1b[32mok\x1b[0m\r\n"[..], 17));

	tty.apply(Change::End(Status::Exited(0))).unwrap();
	assert_eq!((tty.status(), tty.control()), (Status::Exited(0), None));
	for change in [
		Change::Write(b"late".to_vec()),
		Change::Resize(Size::DEFAULT),
		Change::Control(control(2)),
		Change::End(Status::Lost),
		Change::Trim(1),
	] {
		assert_eq!(tty.fit(&change), Err(Refusal::Ended));
		assert_eq!(tty.clone().apply(change), Err(Refusal::Ended));
	}
}

#[test]
fn a_terminal_refuses_what_it_cannot_hold() {
	let tty = terminal();
	for (change, refusal) in [
		(Change::Write(Vec::new()), Refusal::Size),
		(Change::Write(vec![b'x'; MAX_WRITE_BYTES + 1]), Refusal::Size),
		(Change::Trim(0), Refusal::Trim),
		(Change::Trim(1), Refusal::Trim),
		(Change::Resize(size(0, 24)), Refusal::Size),
		(Change::Resize(size(80, MAX_ROWS + 1)), Refusal::Size),
		(Change::End(Status::Running), Refusal::Running),
	] {
		assert_eq!(tty.clone().apply(change.clone()), Err(refusal), "{change:?}");
		assert_eq!(tty.fit(&change), Err(refusal), "{change:?}");
	}
	let named = |title: String, command: &str| Tty::new(title, command.into(), Size::DEFAULT, None);
	assert_eq!(named("two\nlines".into(), "make").unwrap_err(), Refusal::Text);
	assert_eq!(
		named("x".repeat(MAX_TITLE_BYTES + 1), "make").unwrap_err(),
		Refusal::Size
	);
	assert_eq!(named("ok".into(), " \n").unwrap_err(), Refusal::Size);
	assert_eq!(named("ok".into(), "printf '\x1b[2J'").unwrap_err(), Refusal::Text);
	assert_eq!(
		named("ok".into(), &"x".repeat(MAX_COMMAND_BYTES + 1)).unwrap_err(),
		Refusal::Size
	);
	assert!(
		named("ok".into(), "make \\\n\t--jobs 4").is_ok(),
		"a command keeps its lines and tabs"
	);
	assert_eq!(
		Tty::new("ok".into(), "make".into(), size(MAX_COLUMNS + 1, 1), None).unwrap_err(),
		Refusal::Size
	);
}

#[test]
fn a_full_terminal_trims_its_oldest_bytes_to_the_end_of_a_line() {
	let mut tty = terminal();
	// Three bytes first, so no count of whole blocks ends on a line.
	tty.apply(Change::Write(b"$ x".to_vec())).unwrap();
	let line = b"0123456789abcdef0123456789abcde\n";
	let block: Vec<u8> = line.iter().copied().cycle().take(MAX_WRITE_BYTES).collect();
	let write = Change::Write(block.clone());
	while tty.bytes().len() + block.len() <= MAX_BYTES {
		assert_eq!(tty.fit(&write), Ok(Vec::new()));
		tty.apply(write.clone()).unwrap();
	}
	assert_eq!(tty.clone().apply(write.clone()), Err(Refusal::Size));
	let room = tty.fit(&write).unwrap();
	let [Change::Trim(count)] = room[..] else {
		panic!("{room:?}")
	};
	assert!(count as usize > TRIM_BYTES && (count as usize) < TRIM_BYTES + TRIM_REACH);
	tty.apply(room[0].clone()).unwrap();
	tty.apply(write).unwrap();
	assert_eq!(tty.gone(), u64::from(count));
	assert_eq!(tty.bytes()[..line.len()], line[..]);
	// Room made once serves the writes that follow.
	assert_eq!(tty.fit(&Change::Write(b"more".to_vec())), Ok(Vec::new()));
}

#[test]
fn outline_and_brief_show_the_command_and_none_of_its_output() {
	let mut tty = terminal();
	tty.apply(Change::Write(b"secret\r\n".to_vec())).unwrap();
	let whole = follow(Detail::Full, &["operate"], Depth::Whole);
	assert_eq!(tty.shown(&whole), tty);
	for quiet in [
		follow(Detail::Outline, &[], Depth::Whole),
		follow(Detail::Full, &[], Depth::Brief),
	] {
		let shown = tty.shown(&quiet);
		assert_eq!(
			(shown.title(), shown.command(), shown.size(), shown.status()),
			("tests", "cargo test", Size::DEFAULT, Status::Running)
		);
		assert_eq!((shown.output(), shown.control()), (&Output::Withheld, None));
		for change in [Change::Write(b"x".to_vec()), Change::Trim(1)] {
			assert_eq!(shown.clone().apply(change), Err(Refusal::Withheld));
		}
		let mut out = Vec::new();
		tty.shown_change(&Change::Write(b"more".to_vec()), &quiet, &mut out);
		tty.shown_change(&Change::Trim(3), &quiet, &mut out);
		tty.shown_change(&Change::Control(control(9)), &quiet, &mut out);
		assert_eq!(out, Vec::new(), "a share that shows none of a change is sent nothing");
		tty.shown_change(&Change::End(Status::Stopped), &quiet, &mut out);
		assert_eq!(out, vec![Change::End(Status::Stopped)]);
	}
}

/// A generator of terminal changes, most of them valid.
fn changes(seed: u64, count: usize, heavy: bool) -> Vec<Change> {
	let mut dice = Dice::new(seed);
	// The bytes draw apart, so what a write holds leaves the sequence of
	// changes as it is.
	let mut text = Dice::new(!seed);
	let mut out = Vec::new();
	for _ in 0..count {
		let change = match dice.below(if heavy { 6 } else { 14 }) {
			0 => Change::Trim(dice.below(300) as u32),
			1 => Change::Resize(size(dice.below(400) as u16, dice.below(140) as u16)),
			2 => Change::Control(dice.one_in(3).then(|| Control {
				word: word(if dice.one_in(2) { "operate" } else { "steer" }),
				reference: Held(dice.below(4) as u32),
			})),
			3 if dice.one_in(40) => Change::End(match dice.below(4) {
				0 => Status::Running,
				1 => Status::Exited(dice.below(3) as i32),
				2 => Status::Stopped,
				_ => Status::Lost,
			}),
			_ => {
				let most = if heavy { MAX_WRITE_BYTES + 40 } else { 200 };
				let len = dice.below(most);
				Change::Write(written(&mut text, len))
			}
		};
		out.push(change);
	}
	out
}

/// What a command writes: text, line ends, multi-byte characters, control
/// bytes, and escape sequences, cut at `len` wherever that falls.
fn written(dice: &mut Dice, len: usize) -> Vec<u8> {
	const PIECES: &[&[u8]] = &[
		b"\n",
		b"\r\n",
		b"\t",
		b"\x07",
		b"\x08",
		"é".as_bytes(),
		"漢字".as_bytes(),
		"🙂".as_bytes(),
		b"\x1b[1;31m",
		b"\x1b[0m",
		b"\x1b[2J",
		b"\x1b[H",
		b"\x1b[?1049h",
		b"\x1b[?1049l",
		b"\x1b[?25l",
		b"\x1b]0;title\x07",
		b"\x1bc",
	];
	let mut bytes = Vec::with_capacity(len);
	while bytes.len() < len {
		if dice.one_in(4) {
			bytes.extend_from_slice(PIECES[dice.below(PIECES.len())]);
		} else {
			bytes.push(b'a' + dice.below(26) as u8);
		}
	}
	bytes.truncate(len);
	bytes
}

#[test]
fn the_laws_hold_for_every_share_and_depth() {
	let follows = laws::follows(&[&[][..], &["operate"], &["steer", "operate"]].map(controls));
	let runs = (0..48).map(|seed| laws::hold(terminal(), &follows, changes(seed, 400, false)));
	let total: laws::Tally = runs.sum();
	assert!(total.accepted > 6_000 && total.refused > 500, "{total:?}");
}

#[test]
fn the_laws_hold_at_the_terminal_bound() {
	let follows = [
		follow(Detail::Outline, &[], Depth::Whole),
		follow(Detail::Full, &["operate"], Depth::Whole),
	];
	let mut room = 0;
	for seed in 0..3 {
		let tally = laws::hold(terminal(), &follows, changes(seed, 600, true));
		assert!(tally.accepted > 150, "seed {seed}: {tally:?}");
		room += tally.room;
	}
	assert!(room > 10, "the generated changes never filled a terminal: {room}");
}

#[test]
fn a_copy_keeps_its_bounds_whatever_its_host_sends() {
	let runs = (0..6).map(|seed| laws::distrust(terminal(), changes(seed, 300, seed % 2 == 0), seed));
	let total: laws::Tally = runs.sum();
	assert!(total.accepted > 600 && total.refused > 600, "{total:?}");
}

#[test]
fn a_terminal_at_every_bound_fits_one_send() {
	// The widest checkpoint output can start in: a sequence behind a marker
	// with every number it keeps at its bound, each joined to the one
	// before it.
	let mut prefix = Parser::default();
	let number = alloc::format!("{}:", parse::MAX_PARAM);
	prefix.discard(
		alloc::format!("\x1b[?{}", number.repeat(parse::MAX_PARAMS)).as_bytes(),
		&mut Modes::default(),
	);
	// Every mode away from its ground, the widest colors, and a region with
	// both of its rows.
	let style = r#"{"foreground":{"rgb":[255,255,255]},"background":{"rgb":[255,255,255]},"marks":127}"#;
	let modes = alloc::format!(
		r#"{{"wraps":false,"cursor":false,"style":{style},"kept":{style},"main":{style},"region":{{"top":118,"bottom":119}}}}"#
	);
	let modes: Modes = serde_json::from_str(&modes).unwrap();
	assert!(modes.valid());
	assert_eq!(serde_json::to_vec(&modes).unwrap().len(), MAX_MODES_BYTES);
	let widest = Tty {
		prefix,
		modes,
		title: "\"".repeat(MAX_TITLE_BYTES),
		command: "\"".repeat(MAX_COMMAND_BYTES),
		size: size(MAX_COLUMNS, MAX_ROWS),
		status: Status::Exited(i32::MIN),
		control: None,
		output: Output::Kept {
			gone: MAX_GONE,
			bytes: vec![0xff; MAX_BYTES],
		},
	};
	widest.check().unwrap();
	let ended = Sent::Snapshot(Snapshot {
		revision: u64::MAX,
		state: widest.clone(),
	});
	let running = Sent::Snapshot(Snapshot {
		revision: u64::MAX,
		state: Tty {
			status: Status::Running,
			control: Some(Control {
				word: word("operate-operate-"),
				reference: Held(u32::MAX),
			}),
			..widest
		},
	});
	for sent in [ended, running] {
		let bytes = sent.encode().unwrap();
		assert!(bytes.len() > MAX_SENT_BYTES - FRAME_BYTES, "{}", bytes.len());
	}
}

/// A terminal of `size` that was written `trimmed` then `kept`, with
/// `trimmed` given up.
fn trimmed(size: Size, trimmed: &[u8], kept: &[u8]) -> Tty {
	let mut tty = terminal();
	tty.apply(Change::Resize(size)).unwrap();
	tty.apply(Change::Write([trimmed, kept].concat())).unwrap();
	tty.apply(Change::Trim(trimmed.len() as u32)).unwrap();
	tty
}
/// The screen a reader draws from what `tty` holds, and the one it draws
/// from every byte the command wrote.
fn both_ways(tty: &Tty, written: &[u8]) -> (Screen, Screen) {
	let mut after = Screen::after_trim(tty.size(), tty.prefix.clone(), tty.modes);
	after.feed(tty.bytes());
	let mut whole = Screen::new(tty.size()).unwrap();
	whole.feed(written);
	(after, whole)
}
fn text(screen: &Screen) -> Vec<alloc::string::String> {
	let line = |row: &Row| {
		row.cells()
			.iter()
			.map(|cell| cell.ch)
			.collect::<alloc::string::String>()
	};
	screen.rows().iter().map(|row| line(row).trim_end().into()).collect()
}
fn first_style(screen: &Screen) -> Style {
	screen.rows()[0].cells()[0].style
}

/// Bytes that touch every mode the screen acts on, between text past ASCII,
/// line ends, moves, sequences the lexer drops, strings addressed to the
/// terminal, and cancels.
fn mode_bytes(dice: &mut Dice, count: usize) -> Vec<u8> {
	const STYLES: [&str; 11] = [
		"",
		"0",
		"1",
		"31",
		"1;44",
		"38;5;200",
		"38;2;1;2;3",
		"7;22",
		"39;49",
		"4:3",
		"48:2::4:5:6",
	];
	const PRIVATE: [u16; 6] = [7, 25, 47, 1047, 1048, 1049];
	const REGIONS: [&str; 8] = ["", "2;5", "3", "0;4", "5;2", "1;200", "130", "2;0"];
	// Characters of two, three, and four bytes, and bytes that are none.
	const TEXT: [&[u8]; 5] = [
		b"ab",
		"\u{e9}".as_bytes(),
		"\u{4e16}".as_bytes(),
		"\u{1f600}".as_bytes(),
		b"\xe4\xb8x",
	];
	// A sequence with an intermediate or a late marker, an escape with an
	// intermediate, a title, a string with an escape inside it, a device
	// string, and a cancel and a substitute inside a sequence.
	const DROPPED: [&[u8]; 8] = [
		b"\x1b[?1049$h",
		b"\x1b[1?h",
		b"\x1b(B",
		b"\x1b]0;title\x07",
		b"\x1b]0;\x1b[?1049h\x07",
		b"\x1bP1$r0m\x1b\\",
		b"\x1b[?10\x1849h",
		b"\x1b[31\x1am",
	];
	let mut out = Vec::new();
	for _ in 0..count {
		let piece = match dice.below(16) {
			0 => alloc::format!("\x1b[{}m", STYLES[dice.below(STYLES.len())]).into_bytes(),
			1 | 2 => {
				let on = if dice.one_in(2) { 'h' } else { 'l' };
				let first = PRIVATE[dice.below(PRIVATE.len())];
				match dice.one_in(4) {
					true => alloc::format!("\x1b[?{first};{}{on}", PRIVATE[dice.below(PRIVATE.len())]),
					false => alloc::format!("\x1b[?{first}{on}"),
				}
				.into_bytes()
			}
			3 => b"\x1b7".to_vec(),
			4 => b"\x1b8".to_vec(),
			5 => b"\x1b[s".to_vec(),
			6 => b"\x1b[u".to_vec(),
			7 => alloc::format!("\x1b[{}r", REGIONS[dice.below(REGIONS.len())]).into_bytes(),
			8 if dice.one_in(4) => b"\x1bc".to_vec(),
			9 => alloc::format!("\x1b[{};{}H", dice.below(12), dice.below(12)).into_bytes(),
			10 => b"\r\n".to_vec(),
			11 | 12 => DROPPED[dice.below(DROPPED.len())].to_vec(),
			_ => TEXT[dice.below(TEXT.len())].to_vec(),
		};
		out.extend_from_slice(&piece);
	}
	out
}

/// Whether `bytes` ask for any mode change.
fn sets_a_mode(bytes: &[u8]) -> bool {
	let (mut parser, mut sets) = (Parser::default(), false);
	for byte in bytes {
		parser.advance(*byte, &mut |action| modes::each(&action, |_| sets = true));
	}
	sets
}

/// At every cut of generated bytes, including cuts inside a sequence, a
/// string, or a character, and at a second cut after it, a screen started
/// from what the trims kept ends with the modes of one fed every byte. It
/// compares modes only: the positions a trim loses, and a size that changes
/// after the trim, belong to the named tests below. Most cases must trim a
/// change to a mode and end off the modes' ground, or the run proves nothing.
#[test]
fn a_trim_keeps_every_mode_the_whole_bytes_leave() {
	let (mut cases, mut reached) = (0_usize, 0_usize);
	for seed in 0..64 {
		let mut dice = Dice::new(seed);
		let bytes = mode_bytes(&mut dice, 48);
		let at = size(1 + dice.below(12) as u16, 1 + dice.below(10) as u16);
		let mut whole = Screen::new(at).unwrap();
		whole.feed(&bytes);
		let shown = alloc::string::String::from_utf8_lossy(&bytes);
		let mut check = |tty: &Tty, gone: usize| {
			let mut after = Screen::after_trim(at, tty.prefix.clone(), tty.modes);
			after.feed(tty.bytes());
			assert_eq!(after.modes(), whole.modes(), "seed {seed}, cut {gone} of {shown:?}");
			cases += 1;
			reached += usize::from(!after.modes().ground() && sets_a_mode(&bytes[..gone]));
		};
		for cut in 1..=bytes.len() {
			let mut tty = trimmed(at, &bytes[..cut], &bytes[cut..]);
			check(&tty, cut);
			let again = cut + dice.below(bytes.len() + 1 - cut);
			if again > cut {
				tty.apply(Change::Trim((again - cut) as u32)).unwrap();
				check(&tty, again);
			}
		}
	}
	assert!(
		reached * 4 >= cases * 3,
		"{reached} of {cases} cases trimmed a mode change and ended off ground"
	);
}

#[test]
fn a_kept_cursor_keeps_its_style_across_a_trim() {
	let (cut, kept) = (b"\x1b[31m\x1b7\x1b[0m", b"\x1b8X");
	let (after, whole) = both_ways(&trimmed(size(8, 2), cut, kept), &[&cut[..], kept].concat());
	assert_eq!(first_style(&whole).foreground, Color::Indexed(1));
	assert_eq!(first_style(&after), first_style(&whole));
}

#[test]
fn leaving_the_alternate_screen_after_a_trim_takes_back_the_main_style() {
	let (cut, kept) = (b"\x1b[31m\x1b[?1049h\x1b[1m", b"\x1b[?1049lX");
	let (after, whole) = both_ways(&trimmed(size(8, 2), cut, kept), &[&cut[..], kept].concat());
	assert!(!first_style(&whole).has(Style::BOLD));
	assert_eq!(first_style(&after), first_style(&whole));
}

#[test]
fn a_trim_keeps_the_scroll_region() {
	let cut = b"\x1b[2;10r";
	let kept = b"1\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n8\r\n9\r\n10\r\n11";
	let (after, whole) = both_ways(&trimmed(size(4, 12), cut, kept), &[&cut[..], kept].concat());
	// The first row stays, and the rows of the region move up past it.
	assert_eq!(&text(&whole)[..3], ["1", "3", "4"]);
	assert_eq!(text(&after), text(&whole));
}

#[test]
fn a_region_kept_across_a_trim_fits_a_later_size() {
	let cut = b"\x1b[2;20r";
	let kept = b"1\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n8\r\n9";
	let mut tty = trimmed(Size::DEFAULT, cut, kept);
	tty.apply(Change::Resize(size(4, 8))).unwrap();
	let (after, whole) = both_ways(&tty, &[&cut[..], kept].concat());
	assert_eq!(&text(&whole)[..2], ["1", "3"]);
	assert_eq!(text(&after), text(&whole));
}

#[test]
fn a_state_spells_out_only_what_differs_from_a_fresh_terminal() {
	let tty = trimmed(Size::DEFAULT, b"\x1b[1m", b"x");
	let held = serde_json::to_value(&tty).unwrap();
	assert!(held.get("modes").is_some());
	// The encoder leaves out a fresh lexer and modes nobody set.
	assert_eq!(held.get("prefix"), None);
	assert_eq!((held["modes"].get("main"), held["modes"].get("region")), (None, None));
	assert_eq!(serde_json::from_value::<Tty>(held.clone()).unwrap(), tty);
	// The decoder refuses each of them spelled out.
	let spelled = |at: &[&str], value: serde_json::Value| {
		let mut state = held.clone();
		let (last, path) = at.split_last().unwrap();
		path.iter().fold(&mut state, |into, key| &mut into[*key])[*last] = value;
		serde_json::from_value::<Tty>(state).is_err()
	};
	assert!(spelled(&["modes"], serde_json::to_value(Modes::default()).unwrap()));
	assert!(spelled(&["prefix"], serde_json::to_value(Parser::default()).unwrap()));
	assert!(spelled(&["modes", "main"], serde_json::Value::Null));
	assert!(spelled(&["modes", "region"], serde_json::Value::Null));
}

#[test]
fn a_source_cannot_start_from_a_withheld_terminal() {
	let terminal = fixtures::terminal(1);
	let held = terminal.shown(&fixtures::follow(Detail::Full, &[], Depth::Brief));
	assert!(held.check().is_ok());
	assert!(matches!(Source::new(held), Err(Refusal::Withheld)));
}

#[test]
fn the_widest_change_fits_its_bound() {
	let widest = Change::Write(vec![0xff; MAX_WRITE_BYTES]);
	terminal().apply(widest.clone()).unwrap();
	laws::change_bound::<Tty>(&widest);
}

/// The text a terminal's bytes print, for a place that shows no terminal:
/// what the command printed, with no sequence, and each line as it was last
/// drawn.
#[test]
fn a_terminal_prints_its_text_without_its_sequences() {
	assert_eq!(printed(b"plain text\n\tindented\n"), "plain text\n\tindented\n");
	assert_eq!(printed(b"\x1b[1;32mok\x1b[0m done\r\n"), "ok done\n", "colored");
	assert_eq!(printed(b"10%\r50%\r100%\r\ndone"), "100%\ndone", "a rewritten line");
	assert_eq!(printed(b"one\r\ntwo\r\n"), "one\ntwo\n", "a line end");
	assert_eq!(
		printed(b"long line\rab"),
		"ab",
		"what prints after a return replaces the line"
	);
	assert_eq!(printed(b"\x1b]0;a title\x07shown"), "shown", "a title is dropped whole");
	assert_eq!(printed(b"bell\x07 and \x08back"), "bell and back", "other controls");
	assert_eq!(
		printed(b"a\xffb\xc3"),
		"a\u{fffd}b",
		"damaged bytes, and a character never finished"
	);
}
