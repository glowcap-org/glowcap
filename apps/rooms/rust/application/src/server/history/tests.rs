//! Retention as values: the tail per room, the global edges, the exact-row
//! edits, and the durable row and file forms.
use super::*;
use crate::{
	room::{place::Place, threads::Threads},
	server::rooms::{MAX_ROOM, RoomKey},
};
use alloc::{format, vec};

/// The line said at `at`, which takes the id after `at`, so a test's lines
/// number upward the way the time does.
fn line(from: &str, text: &str, at: u64) -> KeptLine {
	KeptLine {
		author: None,
		id: LineId::new(at + 1).unwrap(),
		from: from.into(),
		text: text.into(),
		previews: crate::open_graph::Selection::default(),
		links: Default::default(),
		place: Place::Main,
		act: None,
		at,
	}
}

/// A line as the index takes it: shared, the way the room and the history
/// hold one body between them.
fn kept(from: &str, text: &str, at: u64) -> Arc<KeptLine> {
	Arc::new(line(from, text, at))
}

#[test]
fn forgetting_a_room_drops_its_tail_and_its_file() {
	let mut index = Index::default();
	index
		.record("Garden", kept("alice", "hi", 1), &Threads::default())
		.unwrap();
	index
		.record("Garden", kept("bob", "yo", 2), &Threads::default())
		.unwrap();
	index.record("Shed", kept("cy", "hey", 3), &Threads::default()).unwrap();
	assert_eq!(
		index.forget_room("garden"),
		Some(Persist::Replace {
			room: "Garden".into(),
			tail: vec![],
			next: 1,
			threads: Threads::default(),
		})
	);
	assert_eq!((index.rooms(), index.lines()), (1, 1));
	assert_eq!(index.next_line("Garden"), 1, "a freed name starts over");
	assert_eq!(index.read("Garden", 8, None).count(), 0);
	assert_eq!(index.forget_room("Garden"), None, "nothing kept, nothing to delete");
}

#[test]
fn a_room_keeps_its_last_lines_and_persists_each_append() {
	let mut index = Index::default();
	let Recorded { token, persist, .. } = index
		.record("Garden", kept("alice", "hi", 1), &Threads::default())
		.unwrap();
	assert_eq!(
		persist,
		Persist::Append {
			room: "Garden".into(),
			line: Arc::new(line("alice", "hi", 1)),
			threads: None,
			evicted: vec![]
		}
	);
	for n in 0..LINES_KEPT {
		index
			.record("garden", kept("bob", &n.to_string(), 2 + n as u64), &Threads::default())
			.unwrap();
	}
	assert_eq!(index.lines(), LINES_KEPT);
	assert_eq!(index.read("GARDEN", 2, None).count(), 2);
	assert_eq!(index.read("Garden", 1000, None).count(), LINES_KEPT);
	assert_eq!(
		index.read("Garden", 1000, None).next().unwrap().text,
		"0",
		"the first line fell off"
	);
	// The dropped row's token names nothing any more.
	assert_eq!(index.forget("Garden", token), None);
}

#[test]
fn edits_and_withdrawals_touch_the_exact_row_and_replace_the_tail() {
	let mut index = Index::default();
	let first = index
		.record("Garden", kept("alice", "one", 1), &Threads::default())
		.unwrap()
		.token;
	let second = index
		.record("Garden", kept("alice", "two", 2), &Threads::default())
		.unwrap()
		.token;
	let updated = index
		.replace("Garden", first, kept("alice", "uno", 1))
		.unwrap()
		.unwrap();
	assert_eq!(
		updated,
		Persist::Replace {
			room: "Garden".into(),
			tail: vec![Arc::new(line("alice", "uno", 1)), Arc::new(line("alice", "two", 2))],
			next: 4,
			threads: Threads::default(),
		}
	);
	assert!(
		index
			.replace("Garden", first, kept("alice", &"x".repeat(MAX_LINE_BYTES + 1), 1))
			.is_err()
	);
	assert_eq!(index.replace("Elsewhere", first, kept("alice", "x", 1)).unwrap(), None);
	let forgotten = index.forget("garden", second).unwrap();
	assert_eq!(
		forgotten,
		Persist::Replace {
			room: "Garden".into(),
			tail: vec![Arc::new(line("alice", "uno", 1))],
			next: 4,
			threads: Threads::default(),
		}
	);
	let emptied = index.forget("Garden", first).unwrap();
	assert_eq!(
		emptied,
		Persist::Replace {
			room: "Garden".into(),
			tail: vec![],
			next: 1,
			threads: Threads::default(),
		}
	);
	assert_eq!(
		(index.rooms(), index.lines()),
		(0, 0),
		"a room without rows or threads releases its slot"
	);
}

#[test]
fn the_server_evicts_the_oldest_room_whole_at_its_edges() {
	let mut index = Index::default();
	for n in 0..ROOMS_KEPT {
		index
			.record(&format!("r{n:03}"), kept("a", "x", n as u64), &Threads::default())
			.unwrap();
	}
	let persist = index
		.record("newest", kept("a", "x", 1000), &Threads::default())
		.unwrap()
		.persist;
	assert_eq!(
		persist,
		Persist::Append {
			room: "newest".into(),
			line: Arc::new(line("a", "x", 1000)),
			threads: None,
			evicted: vec!["r000".into()]
		}
	);
	assert_eq!(index.rooms(), ROOMS_KEPT);
	// The line ceiling evicts too: fill one room past its share of the total.
	let mut index = Index::default();
	for room in 0..9 {
		for n in 0..LINES_KEPT {
			index
				.record(
					&format!("room{room}"),
					kept("a", "x", (room * LINES_KEPT + n) as u64),
					&Threads::default(),
				)
				.unwrap();
		}
	}
	assert!(index.lines() <= LINES_KEPT_TOTAL);
	assert_eq!(index.read("room0", 1, None).count(), 0, "the oldest room left whole");
}

#[test]
fn a_line_past_the_ceiling_evicts_until_both_limits_hold() {
	let mut index = Index::default();
	// Rooms kept only for an open thread: their opener was withdrawn, so
	// letting one go frees no line.
	let quiet = 8;
	for n in 0..quiet {
		let opener = KeptLine {
			place: Place::Opens(ThreadWord::from_bits(n)),
			..line("a", "opens", n as u64)
		};
		let token = index
			.record(&format!("quiet{n}"), Arc::new(opener), &Threads::default())
			.unwrap()
			.token;
		index.forget(&format!("quiet{n}"), token).unwrap();
	}
	assert_eq!((index.rooms(), index.lines()), (quiet as usize, 0));
	let mut at = 100;
	for n in 0..LINES_KEPT_TOTAL {
		index
			.record(
				&format!("busy{}", n / LINES_KEPT),
				kept("a", "x", at),
				&Threads::default(),
			)
			.unwrap();
		at += 1;
	}
	assert_eq!(index.lines(), LINES_KEPT_TOTAL);
	let Persist::Append { evicted, .. } = index
		.record("late", kept("a", "x", at), &Threads::default())
		.unwrap()
		.persist
	else {
		panic!("a recorded line appends");
	};
	assert!(
		index.lines() <= LINES_KEPT_TOTAL,
		"the index holds {} lines past its ceiling of {LINES_KEPT_TOTAL}",
		index.lines()
	);
	assert!(index.rooms() <= ROOMS_KEPT);
	// Rooms that hold no line cannot relieve the line limit, so they stay.
	assert_eq!(
		evicted,
		vec!["busy0".to_string()],
		"the least recently used room with rows"
	);
	for n in 0..quiet {
		assert!(
			index.threads(&format!("quiet{n}")).is_open(ThreadWord::from_bits(n)),
			"quiet{n} keeps its thread"
		);
	}
}

#[test]
fn a_restore_trims_validates_and_names_what_it_evicted() {
	let mut index = Index::default();
	let mut lines: Vec<KeptLine> = (0..LINES_KEPT + 5)
		.map(|n| line("a", &n.to_string(), n as u64))
		.collect();
	index
		.restore_room("Garden", lines.clone(), 1, Threads::default())
		.unwrap();
	assert_eq!(index.read("Garden", 1000, None).count(), LINES_KEPT);
	assert_eq!(
		index.restore_room("garden", vec![], 1, Threads::default()).unwrap_err(),
		Error::Repeated
	);
	lines[0].from = String::new();
	assert_eq!(
		index.restore_room("Other", lines, 1, Threads::default()).unwrap_err(),
		Error::Line
	);
	assert_eq!(
		index.restore_room("", vec![], 1, Threads::default()).unwrap_err(),
		Error::RoomName
	);
	let mut index = Index::default();
	for n in 0..ROOM_FILES {
		index
			.restore_room(
				&format!("r{n:03}"),
				vec![line("a", "x", n as u64)],
				1,
				Threads::default(),
			)
			.unwrap();
	}
	assert_eq!(index.take_evicted(), vec!["r000".to_string()]);
	assert!(index.take_evicted().is_empty());
	// A restored row has no token, so no line capability governs it.
	assert_eq!(index.forget("r001", Token(0)), None);
}

#[test]
fn rows_and_file_names_round_trip_the_durable_forms() {
	let encoded = encode_line(&line("alice", "hi \"there\"", 7));
	assert_eq!(
		encoded,
		r#"{"version":2,"id":8,"from":"alice","text":"hi \"there\"","at":7}"#
	);
	assert_eq!(decode_line(&encoded).unwrap(), line("alice", "hi \"there\"", 7));
	assert_eq!(decode_line("{").unwrap_err(), Error::Json);
	assert_eq!(
		decode_line(r#"{"version":3,"id":1,"from":"a","text":"x","at":1}"#).unwrap_err(),
		Error::Version
	);
	let selected = KeptLine {
		previews: crate::open_graph::Selection::all("https://example.com"),
		..line("alice", "https://example.com", 8)
	};
	assert_eq!(decode_line(&encode_line(&selected)).unwrap(), selected);
	assert_eq!(
		decode_line(r#"{"version":2,"id":1,"from":"a","text":"https://example.com","previews":[],"at":1}"#)
			.unwrap_err(),
		Error::Line,
	);
	assert_eq!(
		decode_line(r#"{"version":2,"id":1,"from":"","text":"x","at":1}"#).unwrap_err(),
		Error::Line
	);
	// A line's links are kept as it carried them, and read back through the
	// rules they were written under.
	let link = "ocapn://abc.tcp-testing-only/s/one";
	let linked = KeptLine {
		links: serde_json::from_str(&format!(r#"[["transcript","{link}"]]"#)).unwrap(),
		..line("alice", "working", 9)
	};
	let encoded = encode_line(&linked);
	assert_eq!(
		encoded,
		format!(r#"{{"version":2,"id":10,"from":"alice","text":"working","links":[["transcript","{link}"]],"at":9}}"#)
	);
	assert_eq!(decode_line(&encoded).unwrap(), linked);
	for links in [
		"[]".into(),
		r#"[["transcript","https://example.com"]]"#.into(),
		format!(r#"[["a transcript","{link}"]]"#),
		format!(r#"[["transcript","{link}"],["terminal","{link}"]]"#),
	] {
		let row = format!(r#"{{"version":2,"id":1,"from":"a","text":"x","links":{links},"at":1}}"#);
		assert_eq!(decode_line(&row).unwrap_err(), Error::Line, "{links}");
	}
	assert_eq!(
		decode_line(r#"{"version":2,"id":1,"from":"a","text":"x","at":1,"extra":true}"#).unwrap_err(),
		Error::Line
	);
	assert_eq!(file_name("Garden"), "Garden.jsonl");
	assert_eq!(file_name("~0000/x y"), "~0000%2Fx%20y.jsonl");
	assert_eq!(file_name("café!"), "caf%C3%A9!.jsonl");
	assert_eq!(room_of_file("caf%C3%A9!.jsonl").as_deref(), Some("café!"));
	assert_eq!(room_of_file("~0000%2Fx%20y.jsonl").as_deref(), Some("~0000/x y"));
	assert_eq!(room_of_file("caf%c3%a9!.jsonl"), None, "not canonical");
	assert_eq!(room_of_file("plain.txt"), None);
	assert_eq!(room_of_file("bad%zz.jsonl"), None);
}

#[test]
fn a_key_too_long_for_the_percent_form_takes_the_hex_form_and_round_trips() {
	use crate::{directory::creation::RecoveryKey, server::rooms::RoomKey};
	let fits = |name: &str| name.len() + STAGED_NAME_BYTES <= FILE_NAME_BYTES;
	// The longest key of each kind: a public name of 32 three-byte
	// characters, folded under its `#`, and a recovery key.
	let public = RoomKey::public(&"\u{4e00}".repeat(crate::server::rooms::MAX_ROOM));
	let recovery = RecoveryKey::from_entropy([0xff; 16]);
	let private = RoomKey::managed(recovery.as_str());
	// The percent form's last fitting length and the first that does not:
	// a three-byte character takes nine bytes there and a letter one.
	let edge = FILE_NAME_BYTES - STAGED_NAME_BYTES - ".jsonl".len();
	let wide = "\u{4e00}".repeat(edge / 9);
	let (at_edge, past_edge) = (
		format!("{wide}{}", "a".repeat(edge % 9)),
		format!("{wide}{}", "a".repeat(edge % 9 + 1)),
	);
	for (key, hex) in [
		(public.as_str(), true),
		(private.as_str(), false),
		(&at_edge, false),
		(&past_edge, true),
	] {
		let name = file_name(key);
		assert_eq!(name.starts_with('='), hex, "{key:?} as {name}");
		assert!(
			fits(&name),
			"{name} with its staged suffix passes {FILE_NAME_BYTES} bytes"
		);
		assert_eq!(room_of_file(&name).as_deref(), Some(key), "{name}");
	}
	assert_eq!(file_name(&at_edge).len(), edge + ".jsonl".len());
	// A hex name only stands for a key the percent form cannot hold.
	assert_eq!(
		room_of_file("=2367617264656e.jsonl"),
		None,
		"#garden fits the percent form"
	);
	assert_eq!(room_of_file(&file_name(&past_edge).to_uppercase()), None);
	assert_eq!(room_of_file("=abc.jsonl"), None, "an odd digit");
	assert_eq!(room_of_file("=.jsonl"), None);
}

#[test]
fn every_key_the_index_admits_names_a_file_that_fits() {
	// A public key folds a name of MAX_ROOM units, and folding a character
	// may lengthen it. Its hex form is the longest name.
	let per_unit = (0..=char::MAX as u32)
		.filter_map(char::from_u32)
		.map(|c| {
			c.to_lowercase()
				.map(char::len_utf8)
				.sum::<usize>()
				.div_ceil(c.len_utf16())
		})
		.max()
		.unwrap();
	assert_eq!(per_unit, 3);
	assert_eq!(1 + per_unit * MAX_ROOM, MAX_HISTORY_KEY_BYTES);
	let longest = 1 + 2 * MAX_HISTORY_KEY_BYTES + ".jsonl".len();
	assert!(
		longest + STAGED_NAME_BYTES <= FILE_NAME_BYTES,
		"a {longest}-byte name with its staged suffix passes {FILE_NAME_BYTES}"
	);
	for wide in ["\u{4e00}", "\u{130}"] {
		let key = RoomKey::public(&wide.repeat(MAX_ROOM));
		assert_eq!(file_name(key.as_str()).len(), longest, "{wide}");
		assert!(validate_room(key.as_str()).is_ok(), "{wide}");
		assert!(validate_room(&format!("{}a", key.as_str())).is_err(), "{wide}");
	}
}

#[test]
fn queued_replacements_share_unchanged_rows_and_preserve_earlier_values() {
	let mut index = Index::default();
	let first = index
		.record("Garden", kept("a", "one", 1), &Threads::default())
		.unwrap()
		.token;
	index
		.record("Garden", kept("b", "two", 2), &Threads::default())
		.unwrap();
	let Some(Persist::Replace { tail: earlier, .. }) = index.replace("Garden", first, kept("a", "uno", 1)).unwrap()
	else {
		panic!("replacement");
	};
	let Some(Persist::Replace { tail: later, .. }) = index.replace("Garden", first, kept("a", "eins", 1)).unwrap()
	else {
		panic!("replacement");
	};
	assert_eq!(earlier[0].text, "uno");
	assert_eq!(later[0].text, "eins");
	assert!(!Arc::ptr_eq(&earlier[0], &later[0]));
	assert!(
		Arc::ptr_eq(&earlier[1], &later[1]),
		"unchanged text is not recopied per queued edit"
	);
}

#[test]
fn kept_rows_hold_their_ids_and_numbering_continues_after_a_restore() {
	let mut index = Index::default();
	assert_eq!(index.next_line("Garden"), 1, "a room that keeps nothing starts at 1");
	index
		.record("Garden", kept("alice", "one", 1), &Threads::default())
		.unwrap();
	index
		.record("Garden", kept("bob", "two", 4), &Threads::default())
		.unwrap();
	assert_eq!(
		index
			.read("Garden", 8, None)
			.map(|row| row.id.get())
			.collect::<Vec<_>>(),
		[2, 5]
	);
	assert_eq!(index.next_line("garden"), 6);
	let rows: Vec<KeptLine> = index.read("Garden", 8, None).cloned().collect();
	let mut restored = Index::default();
	restored.restore_room("Garden", rows, 1, Threads::default()).unwrap();
	assert_eq!(
		restored.next_line("Garden"),
		6,
		"a restored room numbers on after its highest id"
	);
	assert_eq!(
		restored
			.read("Garden", 8, None)
			.map(|row| row.id.get())
			.collect::<Vec<_>>(),
		[2, 5]
	);
	restored
		.record("Garden", kept("cy", "three", 5), &Threads::default())
		.unwrap();
	assert_eq!(restored.next_line("Garden"), 7);
	assert_eq!(restored.next_line("Shed"), 1);
}

#[test]
fn a_line_must_number_after_the_last_one_kept_and_keep_its_id_when_replaced() {
	let mut index = Index::default();
	let first = index
		.record("Garden", kept("a", "one", 4), &Threads::default())
		.unwrap()
		.token;
	assert_eq!(
		index
			.record("Garden", kept("a", "again", 4), &Threads::default())
			.unwrap_err(),
		Error::Line
	);
	assert_eq!(
		index
			.record("Garden", kept("a", "back", 1), &Threads::default())
			.unwrap_err(),
		Error::Line
	);
	assert_eq!(
		index.replace("Garden", first, kept("a", "renumbered", 7)).unwrap_err(),
		Error::Line
	);
	assert_eq!(
		index
			.read("Garden", 8, None)
			.map(|row| row.text.as_str())
			.collect::<Vec<_>>(),
		["one"]
	);
	let mut lines = vec![line("a", "x", 3), line("a", "y", 3)];
	assert_eq!(
		index
			.restore_room("Shed", lines.clone(), 1, Threads::default())
			.unwrap_err(),
		Error::Line
	);
	lines.reverse();
	assert_eq!(
		index.restore_room("Hall", lines, 1, Threads::default()).unwrap_err(),
		Error::Line
	);
}

#[test]
fn a_restored_row_stays_immutable_and_withdrawable_by_no_one() {
	let mut index = Index::default();
	index
		.restore_room("Garden", vec![line("a", "kept", 1)], 1, Threads::default())
		.unwrap();
	// No token names a restored row, so nothing edits or withdraws it, and
	// its id is not a way in.
	for token in [Token(0), Token(1), Token(2)] {
		assert_eq!(index.forget("Garden", token), None);
		assert_eq!(index.replace("Garden", token, kept("a", "edited", 1)), Ok(None));
	}
	let rows: Vec<_> = index.read("Garden", 8, None).collect();
	assert_eq!((rows.len(), rows[0].text.as_str(), rows[0].id.get()), (1, "kept", 2));
}

#[test]
fn a_persisted_row_without_a_valid_id_is_refused() {
	assert_eq!(
		decode_line(r#"{"version":1,"from":"a","text":"x","at":1}"#).unwrap_err(),
		Error::Earlier,
		"no id is a row an earlier Rooms wrote"
	);
	assert_eq!(
		decode_line(r#"{"version":2,"from":"a","text":"x","at":1}"#),
		Err(Error::Line)
	);
	for id in ["0", "9007199254740992", "-1", "1.5", r#""7""#, "null"] {
		let row = format!(r#"{{"version":2,"id":{id},"from":"a","text":"x","at":1}}"#);
		assert_eq!(decode_line(&row).unwrap_err(), Error::Line, "{id}");
	}
}

#[test]
fn a_withdrawn_newest_line_keeps_its_id_spent_across_a_restore() {
	let mut index = Index::default();
	index
		.record("Garden", kept("a", "one", 0), &Threads::default())
		.unwrap();
	let newest = index
		.record("Garden", kept("a", "two", 1), &Threads::default())
		.unwrap()
		.token;
	let Some(Persist::Replace { tail, next, .. }) = index.forget("Garden", newest) else {
		panic!("withdrawal replaces the tail");
	};
	assert_eq!((tail.len(), next), (1, 3));
	assert_eq!(index.next_line("Garden"), 3, "withdrawal does not lower the mark");
	// The file holds the mark beside the rows, and the room restores to it.
	let rows: Vec<KeptLine> = tail.iter().map(|row| (**row).clone()).collect();
	let mut restored = Index::default();
	restored.restore_room("Garden", rows, next, Threads::default()).unwrap();
	assert_eq!(restored.next_line("Garden"), 3);
	assert_eq!(
		restored
			.record("Garden", kept("a", "reuse", 1), &Threads::default())
			.unwrap_err(),
		Error::Line
	);
	restored
		.record("Garden", kept("a", "three", 2), &Threads::default())
		.unwrap();
}

#[test]
fn a_header_row_carries_the_mark_and_is_read_only_as_a_header() {
	let none = Threads::default();
	assert_eq!(encode_header(7, &none), r#"{"version":2,"next":7}"#);
	assert_eq!(
		decode_header(&encode_header(7, &none)),
		Ok(Some(Header { next: 7, threads: none }))
	);
	assert_eq!(decode_header(&encode_line(&line("a", "x", 1))), Ok(None));
	assert_eq!(decode_header(r#"{"version":3,"next":7}"#), Err(Error::Version));
	for next in ["0", "9007199254740993"] {
		assert_eq!(
			decode_header(&format!(r#"{{"version":2,"next":{next}}}"#)),
			Err(Error::Line),
			"{next}"
		);
	}
}
