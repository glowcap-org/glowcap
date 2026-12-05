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
	prefix.discard(alloc::format!("\x1b[?{}", number.repeat(parse::MAX_PARAMS)).as_bytes());
	let widest = Tty {
		prefix,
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
