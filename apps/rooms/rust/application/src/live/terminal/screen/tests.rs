//! The screen's behavior on the sequences it knows, and its soundness under
//! bytes nobody chose.
use super::*;
use crate::live::{
	laws::Dice,
	terminal::{Cell, MAX_COLUMNS, MAX_ROWS, MAX_WRITE_BYTES},
};
use alloc::{string::String, vec, vec::Vec};

fn size(columns: u16, rows: u16) -> Size {
	Size { columns, rows }
}

fn screen(columns: u16, rows: u16, bytes: &[u8]) -> Screen {
	let mut screen = Screen::new(size(columns, rows)).unwrap();
	screen.feed(bytes);
	screen
}
fn line(row: &Row) -> String {
	let cells = row.cells().iter().filter(|cell| !cell.is_tail());
	cells.map(|cell| cell.ch).collect::<String>().trim_end().into()
}
fn text(screen: &Screen) -> Vec<String> {
	screen.rows().iter().map(line).collect()
}
fn at(screen: &Screen) -> (u16, u16) {
	(screen.cursor().row, screen.cursor().column)
}

#[test]
fn text_lands_where_a_terminal_puts_it() {
	let seen = screen(10, 3, b"one\r\ntwo\tx\r\nabcdefghijkl");
	assert_eq!(text(&seen), ["two     x", "abcdefghij", "kl"]);
	assert_eq!(seen.history().map(line).collect::<Vec<_>>(), ["one"]);
	assert!(seen.rows()[1].wrapped() && !seen.rows()[0].wrapped());
	assert_eq!(at(&seen), (2, 2));

	// A line feed alone moves down and keeps the column.
	assert_eq!(text(&screen(10, 3, b"ab\ncd\x08\x08e")), ["ab", "  ed", ""]);
	// A carriage return alone overwrites, the way a progress bar redraws.
	assert_eq!(text(&screen(10, 2, b"10%\r100%")), ["100%", ""]);
	// With wrapping off the last column takes every character after it.
	assert_eq!(text(&screen(4, 2, b"\x1b[?7labcdef")), ["abcf", ""]);
}

#[test]
fn the_cursor_and_the_erasers_act_inside_the_grid() {
	let seen = screen(
		6,
		4,
		b"aaaaaa\r\nbbbbbb\r\ncccccc\r\ndddddd\x1b[2;3H\x1b[K\x1b[3;3H\x1b[1K\x1b[4;2H\x1b[2X",
	);
	assert_eq!(text(&seen), ["aaaaaa", "bb", "   ccc", "d  ddd"]);
	let seen = screen(6, 4, b"aaaaaa\r\nbbbbbb\r\ncccccc\r\ndddddd\x1b[2;3H\x1b[J");
	assert_eq!(text(&seen), ["aaaaaa", "bb", "", ""]);
	let seen = screen(6, 4, b"aaaaaa\r\nbbbbbb\r\ncccccc\r\ndddddd\x1b[3;3H\x1b[1J");
	assert_eq!(text(&seen), ["", "", "   ccc", "dddddd"]);
	let seen = screen(6, 2, b"abcdef\x1b[1;2H\x1b[2@\x1b[1;6H\x1b[3D\x1b[P");
	assert_eq!(text(&seen), ["a bcd", ""]);
	// Every move stops at an edge, however far it asks to go.
	let seen = screen(
		6,
		4,
		b"\x1b[99;99H\x1b[999A\x1b[999D\x1b[999B\x1b[999C\x1b[0;0H\x1b[9999999999d",
	);
	assert_eq!(at(&seen), (3, 0));
	assert_eq!(at(&screen(6, 4, b"\x1b[2;4H\x1b7\x1b[H\x1b8")), (1, 3));
	assert_eq!(
		at(&screen(6, 4, b"\x1b[3;2H\x1b[s\x1b[H\x1b[u\x1b[2E\x1b[1F\x1b[5G")),
		(2, 4)
	);
}

#[test]
fn a_region_scrolls_and_the_rest_stays() {
	let rows = b"1\r\n2\r\n3\r\n4\r\n5";
	let mut seen = screen(4, 5, rows);
	seen.feed(b"\x1b[2;4r\x1b[4;1H\nx");
	assert_eq!(text(&seen), ["1", "3", "4", "x", "5"]);
	assert_eq!(seen.history().len(), 0, "a row that leaves a region is not history");
	seen.feed(b"\x1b[2;1H\x1bM");
	assert_eq!(text(&seen), ["1", "", "3", "4", "5"]);
	seen.feed(b"\x1b[3;1H\x1b[L");
	assert_eq!(text(&seen), ["1", "", "", "3", "5"]);
	seen.feed(b"\x1b[2;1H\x1b[2M");
	assert_eq!(text(&seen), ["1", "3", "", "", "5"]);
	seen.feed(b"\x1b[r\x1b[2S");
	assert_eq!(text(&seen), ["", "", "5", "", ""]);
	assert_eq!(seen.history().map(line).collect::<Vec<_>>(), ["1", "3"]);
	seen.feed(b"\x1b[T");
	assert_eq!(text(&seen), ["", "", "", "5", ""]);
}

#[test]
fn a_style_is_what_the_sequence_selected() {
	let seen = screen(
		20,
		1,
		b"\x1b[1;31;44ma\x1b[0;38;5;200mb\x1b[38;2;1;2;3;48:2::4:5:6mc\x1b[m\x1b[4:3;97;9md\x1b[4:0;22;7me",
	);
	let cells = seen.rows()[0].cells();
	let style = |at: usize| cells[at].style;
	assert!(style(0).has(Style::BOLD) && !style(0).has(Style::ITALIC));
	assert_eq!(
		(style(0).foreground, style(0).background),
		(Color::Indexed(1), Color::Indexed(4))
	);
	assert_eq!(
		(style(1).foreground, style(1).background),
		(Color::Indexed(200), Color::Default)
	);
	assert!(!style(1).has(Style::BOLD));
	assert_eq!(
		(style(2).foreground, style(2).background),
		(Color::Rgb(1, 2, 3), Color::Rgb(4, 5, 6))
	);
	assert!(style(3).has(Style::UNDERLINE) && style(3).has(Style::STRUCK));
	assert_eq!(style(3).foreground, Color::Indexed(15));
	assert!(!style(4).has(Style::UNDERLINE) && style(4).has(Style::INVERSE) && style(4).has(Style::STRUCK));
	// A color cut short ends the sequence and marks nothing.
	let seen = screen(4, 1, b"\x1b[38;2;1mx\x1b[38;7;1my");
	assert_eq!(seen.rows()[0].cells()[0].style, Style::default());
	assert_eq!(seen.rows()[0].cells()[1].style, Style::default());
}

#[test]
fn a_wide_character_takes_two_cells_and_never_half() {
	let seen = screen(6, 2, "a\u{4e16}b".as_bytes());
	let cells = seen.rows()[0].cells();
	assert_eq!(
		cells.iter().map(|cell| cell.ch).collect::<Vec<_>>(),
		['a', '\u{4e16}', Cell::TAIL, 'b']
	);
	// Writing over either half blanks the other.
	assert_eq!(text(&screen(6, 2, "a\u{4e16}b\x1b[1;2Hx".as_bytes())), ["ax b", ""]);
	assert_eq!(text(&screen(6, 2, "a\u{4e16}b\x1b[1;3Hx".as_bytes())), ["a xb", ""]);
	// A wide character that does not fit the row starts the next one.
	assert_eq!(text(&screen(3, 2, "ab\u{4e16}".as_bytes())), ["ab", "\u{4e16}"]);
	// A mark that takes no cell is dropped, and a damaged byte is shown.
	assert_eq!(text(&screen(6, 1, b"e\xcc\x81\xffz\xe4\xb8")), ["e\u{fffd}z"]);
	// Each damaged byte shows once, and the character after it survives.
	assert_eq!(
		text(&screen(8, 1, b"\xe4\xb8x\xc0\xafy")),
		["\u{fffd}x\u{fffd}\u{fffd}y"]
	);
}

#[test]
fn a_full_screen_program_leaves_the_main_screen_as_it_was() {
	let mut seen = screen(8, 2, b"\x1b[31mprompt$ \x1b[?1049h\x1b[2J\x1b[Hmenu\r\n\r\n\r\nitem");
	assert!(seen.alternate());
	assert_eq!(text(&seen), ["", "item"]);
	assert_eq!(seen.history().len(), 0, "the alternate screen has no history");
	seen.feed(b"\x1b[?1049lls");
	assert!(!seen.alternate());
	assert_eq!(text(&seen), ["prompt$", "ls"]);
	assert_eq!(seen.rows()[1].cells()[0].style.foreground, Color::Indexed(1));
	seen.feed(b"\x1b[?25l");
	assert!(!seen.cursor().visible);
	seen.feed(b"\x1bc");
	assert!(seen.cursor().visible && text(&seen) == ["", ""]);
}

#[test]
fn nothing_a_command_writes_reaches_past_the_grid() {
	let quiet = screen(20, 2, b"ab");
	// A status query, a device query, a title, a clipboard write, a device
	// string, and a sequence with a marker this screen does not know.
	let asks: &[&[u8]] = &[
		b"\x1b[6n",
		b"\x1b[c",
		b"\x1b[>0c",
		b"\x1b]0;a title\x07",
		b"\x1b]52;c;c2VjcmV0\x1b\\",
		b"\x1bP1$r0m\x1b\\",
		b"\x1b_application\x1b\\",
		b"\x1b[?1000h\x1b[?2004h",
		b"\x1b[>4;2m",
		b"\x1b[ q\x1b(B\x1b=",
		b"\x1b]never closed\x18",
	];
	for ask in asks {
		let mut seen = quiet.clone();
		seen.feed(ask);
		assert_eq!(seen, quiet, "{:?}", String::from_utf8_lossy(ask));
	}
	// A string left open swallows what follows it, and no more than that.
	let mut seen = quiet.clone();
	seen.feed(b"\x1b]0;open");
	seen.feed(&[b'x'; 4096]);
	seen.feed(b"\x07cd");
	assert_eq!(text(&seen), ["abcd", ""]);
}

#[test]
fn a_new_size_keeps_what_fits() {
	let mut seen = screen(6, 4, "abcdef\r\n123\u{4e16}\r\nx".as_bytes());
	seen.resize(size(4, 2)).unwrap();
	// The wide character lost a cell, so it went whole.
	assert_eq!(text(&seen), ["123", "x"]);
	assert_eq!(seen.history().map(line).collect::<Vec<_>>(), ["abcdef"]);
	assert_eq!(at(&seen), (1, 1));
	seen.resize(size(8, 4)).unwrap();
	assert_eq!(text(&seen), ["123", "x", "", ""]);
	assert_eq!(seen.resize(size(0, 4)), Err(Refusal::Size));
	assert_eq!(Screen::new(size(MAX_COLUMNS + 1, 4)).unwrap_err(), Refusal::Size);
	// Blank rows under the cursor go before any text does.
	let mut seen = screen(6, 4, b"a\r\nb");
	seen.resize(size(6, 2)).unwrap();
	assert_eq!((text(&seen), seen.history().len()), (vec!["a".into(), "b".into()], 0));
}

#[test]
fn the_history_stays_inside_its_bounds() {
	let mut seen = Screen::new(size(MAX_COLUMNS, 2)).unwrap();
	// Every row is as wide as a row gets, on a background, so none is short.
	let mut row = b"\x1b[41m".to_vec();
	row.extend(core::iter::repeat_n(b'x', usize::from(MAX_COLUMNS)));
	row.extend(b"\r\n");
	for _ in 0..MAX_HISTORY_CELLS / usize::from(MAX_COLUMNS) + 50 {
		seen.feed(&row);
	}
	let cells: usize = seen.history().map(|row| row.cells().len()).sum();
	assert!(cells <= MAX_HISTORY_CELLS && cells > MAX_HISTORY_CELLS - 2 * usize::from(MAX_COLUMNS));
	let mut seen = Screen::new(size(2, 2)).unwrap();
	for _ in 0..MAX_HISTORY_ROWS + 50 {
		seen.feed(b"y\r\n");
	}
	assert_eq!(seen.history().len(), MAX_HISTORY_ROWS);
	seen.feed(b"\x1b[3J");
	assert_eq!(seen.history().len(), 0);
}

/// Bytes nobody chose: text, the pieces sequences are made of, and noise.
fn soup(dice: &mut Dice, len: usize) -> Vec<u8> {
	const PIECES: &[&[u8]] = &[
		b"\x1b[",
		b"\x1b",
		b"\x1b]",
		b"\x1bP",
		b"\x1b\\",
		b"\x07",
		b"\r",
		b"\n",
		b"\t",
		b"\x08",
		b";",
		b":",
		b"?",
		b"H",
		b"J",
		b"K",
		b"L",
		b"M",
		b"P",
		b"@",
		b"X",
		b"S",
		b"T",
		b"m",
		b"r",
		b"h",
		b"l",
		b"A",
		b"B",
		b"C",
		b"D",
		b"d",
		b"G",
		b"c",
		b"7",
		b"8",
		b"38",
		b"48",
		b"2",
		b"5",
		b"1049",
		b"25",
		b"7",
		b"0",
		b"1",
		b"9999",
		"\u{4e16}".as_bytes(),
		"\u{1f600}".as_bytes(),
		"\u{301}".as_bytes(),
		b"\xe4",
		b"\xff",
		b"\x18",
	];
	let mut out = Vec::new();
	while out.len() < len {
		match dice.below(8) {
			0 => out.push(dice.below(256) as u8),
			1 | 2 => out.extend((0..dice.below(12)).map(|_| b' ' + dice.below(95) as u8)),
			3 => out.extend(alloc::format!("{}", dice.below(400)).bytes()),
			// A whole sequence, so the screen's own paths run and not only
			// the reader's way out of a broken one.
			4 | 5 => {
				const NUMBERS: &[usize] = &[0, 1, 2, 3, 4, 5, 7, 25, 31, 38, 42, 47, 48, 1049];
				const ENDS: &[u8] = b"ABCDEFGHJKLMPSTXdfhlmrsu@";
				out.extend(if dice.one_in(3) { &b"\x1b[?"[..] } else { &b"\x1b["[..] });
				for at in 0..dice.below(4) {
					let number = if dice.one_in(3) {
						dice.below(60)
					} else {
						NUMBERS[dice.below(NUMBERS.len())]
					};
					let joint = if dice.one_in(8) { ":" } else { ";" };
					out.extend(alloc::format!("{}{number}", if at == 0 { "" } else { joint }).bytes());
				}
				out.push(ENDS[dice.below(ENDS.len())]);
			}
			_ => out.extend(PIECES[dice.below(PIECES.len())]),
		}
	}
	out
}

#[test]
fn the_less_common_moves_land_where_the_common_ones_do() {
	// Index and next line, the escapes for a line feed and for a new line.
	assert_eq!(text(&screen(5, 2, b"ab\x1bDc")), ["ab", "  c"]);
	assert_eq!(text(&screen(5, 2, b"ab\x1bEc")), ["ab", "c"]);
	// Relative and absolute moves under their other names.
	assert_eq!(text(&screen(5, 1, b"a\x1b[2ab")), ["a  b"]);
	assert_eq!(text(&screen(5, 2, b"a\x1b[1eb")), ["a", " b"]);
	assert_eq!(text(&screen(5, 1, b"abc\x1b[2`X")), ["aXc"]);
	assert_eq!(text(&screen(5, 2, b"\x1b[2;2fX")), ["", " X"]);
	// With wrapping off the last column is written over, and a wide
	// character takes the last two.
	assert_eq!(text(&screen(4, 1, b"\x1b[?7labcdef")), ["abcf"]);
	assert_eq!(text(&screen(4, 1, "\x1b[?7labc\u{4e16}".as_bytes())), ["ab\u{4e16}"]);
	assert_eq!(text(&screen(4, 2, b"\x1b[?7l\x1b[?7habcdef")), ["abcd", "ef"]);
	// A kept cursor remembers that its row was full.
	assert_eq!(text(&screen(3, 2, b"abc\x1b7\x1b[1;1H\x1b8d")), ["abc", "d"]);
	assert_eq!(text(&screen(4, 1, b"ab\x1b[?1048hcd\x1b[?1048lX")), ["abXd"]);
	// The older names for the alternate screen show and leave it too.
	for mode in ["47", "1047"] {
		let mut seen = screen(4, 1, alloc::format!("main\x1b[?{mode}h\x1b[Halt").as_bytes());
		assert!(seen.alternate() && text(&seen) == ["alt"]);
		seen.feed(alloc::format!("\x1b[?{mode}l").as_bytes());
		assert!(!seen.alternate() && text(&seen) == ["main"]);
	}
}

#[test]
fn an_erase_leaves_the_background_in_use_and_holds_no_cells_for_it() {
	let red = Color::Indexed(1);
	let seen = screen(4, 2, b"ab\r\ncd\x1b[41m\x1b[2J");
	for row in seen.rows() {
		assert!(row.cells().is_empty() && row.rest() == red);
	}
	// Writing on an erased row keeps the color before and after the text.
	let seen = screen(4, 1, b"\x1b[41m\x1b[2J\x1b[49m\x1b[1;2HX");
	let row = &seen.rows()[0];
	assert_eq!(
		row.cells(),
		[
			Cell::space(red),
			Cell {
				ch: 'X',
				style: Style::default()
			}
		]
	);
	assert_eq!(row.rest(), red);
	// Erasing to the start colors those cells and leaves the rest alone.
	let seen = screen(4, 1, b"abcd\x1b[42m\x1b[1;2H\x1b[1K");
	let row = &seen.rows()[0];
	assert_eq!(row.cells()[..2], [Cell::space(Color::Indexed(2)); 2]);
	assert_eq!((line(row).as_str(), row.rest()), ("  cd", Color::Default));
	// A scroll leaves rows on the background in use.
	let seen = screen(4, 2, b"a\r\nb\x1b[44m\r\nc");
	assert_eq!(
		(seen.rows()[0].rest(), seen.rows()[1].rest()),
		(Color::Default, Color::Indexed(4))
	);
	// Cells deleted from a row are made up at its end on that background,
	// and cells inserted push the rest off it.
	let seen = screen(6, 1, b"abcdef\x1b[41m\x1b[1;2H\x1b[2P");
	let row = &seen.rows()[0];
	assert_eq!(line(row), "adef");
	assert_eq!(row.cells()[4..], [Cell::space(red); 2]);
	let seen = screen(6, 1, b"abcdef\x1b[41m\x1b[1;2H\x1b[2@");
	let row = &seen.rows()[0];
	assert_eq!(line(row), "a  bcd");
	assert_eq!(row.cells()[1..3], [Cell::space(red); 2]);
	// A row erased to its end no longer runs on into the next.
	let wrapped = screen(10, 2, b"abcdefghijkl");
	assert!(wrapped.rows()[0].wrapped());
	assert!(screen(10, 2, b"abcdefghijkl\x1b[1;1H\x1b[5X").rows()[0].wrapped());
	let cut = [
		"\x1b[1;1H\x1b[2K",
		"\x1b[1;5H\x1b[K",
		"\x1b[1;10H\x1b[1K",
		"\x1b[1;1H\x1b[J",
		"\x1b[1;8H\x1b[9X",
		"\x1b[1;1H\x1b[P",
		"\x1b[1;1H\x1b[@",
	];
	for erase in cut {
		let mut seen = wrapped.clone();
		seen.feed(erase.as_bytes());
		assert!(!seen.rows()[0].wrapped(), "{erase:?}");
	}
}

#[test]
fn a_reset_and_a_new_size_keep_what_the_main_screen_held() {
	// A reset forgets what the command set and keeps what scrolled away.
	let mut seen = screen(4, 2, b"\x1b[31ma\r\nb\r\nc\x1b[2;2r\x1bc");
	assert_eq!(text(&seen), ["", ""]);
	assert_eq!(seen.history().map(line).collect::<Vec<_>>(), ["a"]);
	sound(&seen);
	seen.feed(b"x\r\ny\r\nz");
	assert_eq!(seen.history().map(line).collect::<Vec<_>>(), ["a", "x"]);
	assert_eq!(seen.rows()[0].cells()[0].style, Style::default());
	sound(&seen);
	// A full-screen program is showing when the size changes. The main
	// screen's rows that no longer fit go to the history, and it comes back
	// at the new size.
	let mut seen = screen(4, 3, b"1\r\n2\r\n3456\x1b[?1049h\x1b[Halt");
	seen.resize(size(3, 2)).unwrap();
	sound(&seen);
	assert_eq!(text(&seen), ["alt", ""]);
	assert_eq!(seen.history().map(line).collect::<Vec<_>>(), ["1"]);
	seen.feed(b"\x1b[?1049l");
	sound(&seen);
	assert_eq!(text(&seen), ["2", "345"]);
	assert_eq!(at(&seen), (1, 2));
}

#[test]
fn a_kept_row_holds_no_more_than_the_cells_it_counts() {
	// Each row grows to the full width, is erased, and scrolls away holding
	// one cell.
	let mut seen = Screen::new(size(MAX_COLUMNS, 4)).unwrap();
	for _ in 0..64 {
		seen.feed(b"\x1b[999Cx\r\x1b[Ka\r\n");
	}
	sound(&seen);
	assert_eq!(seen.history().len(), 61);
	assert!(seen.history().all(|row| row.cells().len() == 1));
}

/// What holds of a screen whatever it was fed.
fn sound(screen: &Screen) {
	let size = screen.size();
	let inside = |row: u16, column: u16| row < size.rows && column < size.columns;
	assert!(inside(screen.row, screen.column), "the cursor left {size:?}");
	assert!(
		inside(screen.kept.row, screen.kept.column),
		"a kept cursor left {size:?}"
	);
	assert!(screen.top <= screen.bottom && screen.bottom < size.rows);
	let mut grids = alloc::vec![&screen.rows];
	if let Some(main) = &screen.main {
		assert!(inside(main.at.row, main.at.column), "the main cursor left {size:?}");
		grids.push(&main.rows);
	}
	for grid in grids {
		assert_eq!(grid.len(), usize::from(size.rows));
		for row in grid {
			assert!(row.cells().len() <= usize::from(size.columns));
			paired(row);
		}
	}
	let mut cells = 0;
	for row in screen.history() {
		paired(row);
		assert_eq!(row.room(), row.cells().len(), "a kept row holds room it does not count");
		cells += row.cells().len();
	}
	assert_eq!(cells, screen.history_cells);
	assert!(screen.history().len() <= MAX_HISTORY_ROWS && cells <= MAX_HISTORY_CELLS);
}
/// Every wide character has its second cell, and no second cell is alone.
fn paired(row: &Row) {
	let cells = row.cells();
	for (at, cell) in cells.iter().enumerate() {
		let wide = !cell.is_tail() && width::cells(cell.ch) == 2;
		let tailed = cells.get(at + 1).is_some_and(Cell::is_tail);
		assert_eq!(
			wide, tailed,
			"a wide character and its second cell part at {at}: {cells:?}"
		);
	}
	assert!(!cells.first().is_some_and(Cell::is_tail));
}

#[test]
fn a_screen_stays_sound_under_bytes_nobody_chose() {
	// What the bytes reached, so a generator that only made noise fails.
	let (mut alternate, mut history, mut wide, mut styled) = (0, 0, 0, 0);
	for seed in 0..200 {
		let mut dice = Dice::new(seed);
		let first = size(1 + dice.below(40) as u16, 1 + dice.below(12) as u16);
		let (mut whole, mut pieces) = (Screen::new(first).unwrap(), Screen::new(first).unwrap());
		for _ in 0..40 {
			let len = 1 + dice.below(300);
			let bytes = soup(&mut dice, len);
			whole.feed(&bytes);
			// However the bytes are cut into sends, the screen is the same.
			let mut rest = &bytes[..];
			while !rest.is_empty() {
				let (now, later) = rest.split_at(1 + dice.below(rest.len()));
				pieces.feed(now);
				rest = later;
			}
			assert_eq!(whole, pieces, "seed {seed}");
			sound(&whole);
			let cells = || whole.rows().iter().flat_map(Row::cells);
			alternate += usize::from(whole.alternate());
			history += usize::from(whole.history().len() > 0);
			wide += usize::from(cells().any(Cell::is_tail));
			styled += usize::from(cells().any(|cell| cell.style != Style::default()));
			if dice.one_in(6) {
				let next = size(1 + dice.below(40) as u16, 1 + dice.below(12) as u16);
				whole.resize(next).unwrap();
				pieces.resize(next).unwrap();
				sound(&whole);
			}
		}
	}
	let reached = [alternate, history, wide, styled];
	assert!(reached.iter().all(|count| *count > 200), "{reached:?}");
}

#[test]
fn a_screen_stays_sound_at_its_largest() {
	let mut dice = Dice::new(7);
	let mut seen = Screen::new(size(MAX_COLUMNS, MAX_ROWS)).unwrap();
	for _ in 0..20 {
		seen.feed(&soup(&mut dice, MAX_WRITE_BYTES));
		sound(&seen);
	}
}
