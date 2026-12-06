//! The file-backed history writer through reservation, restart and repair.
use super::*;
use rooms_testing::scratch::Scratch;

fn restore_blocking(directory: PathBuf) -> Result<(Backend, Index), Error> {
	let Opened { backend, index, .. } = open_blocking(directory, true, None)?;
	Ok((backend, index.unwrap()))
}

fn kept_as(id: u64, text: &str) -> KeptLine {
	let row = format!(
		r#"{{"version":2,"id":{id},"from":"ada","text":{},"at":7}}"#,
		serde_json::json!(text)
	);
	decode_line(&row).unwrap()
}

#[test]
fn a_crashed_compaction_is_swept_and_the_room_still_restores() {
	let temp = Scratch::create("history");
	let room = temp.join(file_name("general"));
	drop(restore_blocking(temp.to_path_buf()).unwrap());
	fs::write(&room, format!("{}\n", encode_line(&kept_as(3, "kept")))).unwrap();
	let debris = temp.join(".general.jsonl.tmp-1-1");
	fs::write(&debris, b"half a compaction").unwrap();
	let (_backend, index) = restore_blocking(temp.to_path_buf()).expect("restores past the debris");
	assert!(!debris.exists(), "the staging file is gone");
	assert_eq!(index.read("general", 10, None).count(), 1);
}

#[test]
fn a_withdrawn_newest_line_stays_spent_across_a_restart() {
	let temp = Scratch::create("history");
	let path = temp.join(file_name("general"));
	let (mut backend, _index) = restore_blocking(temp.to_path_buf()).unwrap();
	backend.append("general", &kept_as(1, "one"), None, &[]).unwrap();
	backend.append("general", &kept_as(2, "two"), None, &[]).unwrap();
	// The newest line is withdrawn, so the file keeps the mark above it.
	backend
		.replace("general", [kept_as(1, "one")].iter(), 3, &Threads::default())
		.unwrap();
	assert_eq!(
		fs::read_to_string(&path).unwrap().lines().next().unwrap(),
		encode_header(3, &Threads::default())
	);
	drop(backend);
	let (mut backend, index) = restore_blocking(temp.to_path_buf()).unwrap();
	assert_eq!(
		(
			backend.load("general").unwrap().next,
			index.read("general", 9, None).count()
		),
		(3, 1)
	);
	// A room with every line withdrawn keeps a header-only file.
	backend.replace("general", [].iter(), 3, &Threads::default()).unwrap();
	drop(backend);
	let (mut backend, index) = restore_blocking(temp.to_path_buf()).unwrap();
	assert_eq!(
		(
			backend.load("general").unwrap().next,
			index.read("general", 9, None).count()
		),
		(3, 0)
	);
	// A freed name deletes the file and starts over.
	backend.replace("general", [].iter(), 1, &Threads::default()).unwrap();
	assert!(!path.exists());
}

fn placed(id: u64, place: &str) -> KeptLine {
	let row = format!(r#"{{"version":2,"id":{id},"from":"ada","text":"x","place":"{place}","at":7}}"#);
	decode_line(&row).unwrap()
}

#[test]
fn open_threads_survive_a_restart_by_replay_and_by_header() {
	use rooms_application::room::place::ThreadWord;
	let word = ThreadWord::from_bits(9);
	let temp = Scratch::create("history");
	let (mut backend, _index) = restore_blocking(temp.to_path_buf()).unwrap();
	backend
		.append("general", &placed(1, &format!("opens:{word}")), None, &[])
		.unwrap();
	backend
		.append("general", &placed(2, &format!("in:{word}")), None, &[])
		.unwrap();
	drop(backend);
	let (mut backend, index) = restore_blocking(temp.to_path_buf()).unwrap();
	let threads = index.threads("general");
	assert!(threads.is_open(word), "rows after no header replay onto the set");
	// Every line is withdrawn, and the header alone keeps the thread open.
	backend.replace("general", [].iter(), 3, &threads).unwrap();
	drop(backend);
	let (mut backend, index) = restore_blocking(temp.to_path_buf()).unwrap();
	assert!(index.threads("general").is_open(word));
	assert_eq!(backend.load("general").unwrap().next, 3);
}

#[test]
fn an_unreadable_room_file_names_itself_and_moving_it_aside_keeps_the_numbering() {
	let row = |id| format!("{}\n", encode_line(&kept_as(id, "kept")));
	let long = format!("#{}", "\u{4e00}".repeat(rooms_application::server::rooms::MAX_ROOM));
	let general = [
		("a corrupt row", format!("{}not json\n{}", row(1), row(2)).into_bytes()),
		("unordered ids", format!("{}{}", row(2), row(1)).into_bytes()),
		("an empty row", format!("{}\n{}", row(1), row(2)).into_bytes()),
		(
			"text that is not UTF-8",
			[row(1).as_bytes(), b"\xff\n", row(2).as_bytes()].concat(),
		),
		(
			"a header no room wrote",
			format!("{{\"version\":2,\"next\":0}}\n{}", row(1)).into_bytes(),
		),
		(
			"a row from before durable line numbers",
			b"{\"version\":1,\"from\":\"ada\",\"text\":\"x\",\"at\":7}\n".to_vec(),
		),
	]
	.map(|(what, bytes)| (what, "general", file_name("general"), bytes));
	let long_name = [(
		"a corrupt row under a long name",
		long.as_str(),
		file_name(&long),
		format!("{}not json\n", row(1)).into_bytes(),
	)];
	// An earlier build wrote every name in the percent form. A room of 24
	// three-byte characters now takes the long form.
	let earlier = format!("#{}", "\u{4e00}".repeat(24));
	let earlier_name = [(
		"a name an earlier build wrote",
		earlier.as_str(),
		format!("%23{}.jsonl", "%E4%B8%80".repeat(24)),
		row(1).into_bytes(),
	)];
	for (what, room, name, bytes) in general.into_iter().chain(long_name).chain(earlier_name) {
		let temp = Scratch::create("history");
		let aside = Scratch::create("history-aside");
		drop(restore_blocking(temp.to_path_buf()).unwrap());
		let reservation = temp.join(numbering::FILE);
		let held = mark(&reservation);
		let path = temp.join(&name);
		fs::write(&path, bytes).unwrap();
		let said = restore_blocking(temp.to_path_buf()).err().expect(what).to_string();
		let named = fs::canonicalize(&path).unwrap();
		assert!(
			said.contains(&format!("room history file {}", named.display()))
				&& said.contains("move that one file out of"),
			"{what} names the file and the remedy: {said}"
		);
		// The remedy as the message gives it.
		fs::rename(&path, aside.join(&name)).unwrap();
		let (_backend, index) = restore_blocking(temp.to_path_buf()).expect(what);
		assert_eq!(index.read(room, 10, None).count(), 0, "{what}");
		assert_eq!(
			mark(&reservation),
			held + (1 << 32),
			"{what}: numbering starts above the reservation the room's lines came from"
		);
	}
}

#[test]
fn a_second_server_on_the_same_history_directory_is_refused() {
	let temp = Scratch::create("history");
	let (_held, _index) = restore_blocking(temp.to_path_buf()).unwrap();
	let refused = restore_blocking(temp.to_path_buf()).err().expect("the lease is held");
	assert!(
		refused.to_string().contains("already held by another server"),
		"names the holder: {refused}"
	);
}

#[test]
fn a_new_room_file_is_created_and_appended_to() {
	let temp = Scratch::create("history");
	let (mut backend, _index) = restore_blocking(temp.to_path_buf()).unwrap();
	backend.append("general", &kept_as(1, "first"), None, &[]).unwrap();
	backend.append("general", &kept_as(2, "second"), None, &[]).unwrap();
	let text = fs::read_to_string(temp.join(file_name("general"))).unwrap();
	assert_eq!(text.lines().count(), 2);
	assert_eq!(backend.grown["general"], 2);
}
#[test]
fn an_unterminated_tail_is_repaired_before_the_next_append() {
	let complete = encode_line(&kept_as(2, "second"));
	let partial_utf8 = b"{\"from\":\"\xc3";
	for (tail, retained, next) in [
		(b"{".as_slice(), 1, 2),
		(complete.as_bytes(), 2, 3),
		(partial_utf8.as_slice(), 1, 2),
	] {
		let temp = Scratch::create("history");
		let path = temp.join(file_name("general"));
		drop(restore_blocking(temp.to_path_buf()).unwrap());
		let mut bytes = format!("{}\n", encode_line(&kept_as(1, "first"))).into_bytes();
		bytes.extend_from_slice(tail);
		fs::write(&path, bytes).unwrap();
		let (mut backend, index) = restore_blocking(temp.to_path_buf()).unwrap();
		assert_eq!(index.read("general", 10, None).count(), retained);
		assert_eq!(index.read("general", 10, None).last().unwrap().id.get(), next - 1);
		backend
			.append("general", &kept_as(next, "following"), None, &[])
			.unwrap();
		drop(backend);
		let (_backend, index) = restore_blocking(temp.to_path_buf()).unwrap();
		assert_eq!(index.read("general", 10, None).count(), retained + 1);
		assert_eq!(index.read("general", 10, None).last().unwrap().id.get(), next);
	}
}

#[test]
fn agent_thread_history_keeps_the_prerequisite_reservation_and_rows() {
	use rooms_application::room::place::ThreadWord;
	let temp = Scratch::create("history");
	let path = temp.join(file_name("general"));
	let reservation = temp.join(numbering::FILE);

	// A prior server published in the first range. Only this plain row
	// made it to disk, but every number in that range was reserved.
	let previous_floor = 1 + (1_u64 << 32);
	fs::write(&reservation, format!("{previous_floor}\n")).unwrap();
	fs::write(
		&path,
		b"{\"version\":2,\"id\":1,\"from\":\"ada\",\"text\":\"one\",\"at\":7}\n",
	)
	.unwrap();
	let (mut backend, mut index) = restore_blocking(temp.to_path_buf()).unwrap();
	assert_eq!(index.read("general", 1, None).next().unwrap().id.get(), 1);
	assert_eq!(mark(&reservation), previous_floor + (1_u64 << 32));

	let word = ThreadWord::from_bits(9);
	let opener = placed(previous_floor, &format!("opens:{word}"));
	let recorded = index
		.record("general", std::sync::Arc::new(opener), &Threads::default())
		.unwrap();
	backend.persist(recorded.persist).unwrap();
	backend
		.persist(index.forget("general", recorded.token).unwrap())
		.unwrap();
	drop(backend);

	let next_floor = mark(&reservation);
	let (_backend, index) = restore_blocking(temp.to_path_buf()).unwrap();
	assert!(
		index.threads("general").is_open(word),
		"withdrawing the opener leaves the thread"
	);
	assert_eq!(index.read("general", 1, None).next().unwrap().id.get(), 1);
	assert_eq!(mark(&reservation), next_floor + (1_u64 << 32));
}
fn mark(path: &std::path::Path) -> u64 {
	fs::read_to_string(path).unwrap().trim().parse().unwrap()
}

#[test]
fn retention_can_be_disabled_without_reusing_reserved_numbers() {
	let temp = Scratch::create("history");
	let reservation = temp.join(numbering::FILE);
	let Opened { index, .. } = open_blocking(temp.to_path_buf(), false, None).unwrap();
	assert!(index.is_none());
	let first = mark(&reservation);

	let (mut backend, _) = restore_blocking(temp.to_path_buf()).unwrap();
	backend.append("general", &kept_as(first, "kept"), None, &[]).unwrap();
	let second = mark(&reservation);
	assert!(second > first);
	drop(backend);

	let before = fs::read(temp.join(file_name("general"))).unwrap();
	let Opened { index, .. } = open_blocking(temp.to_path_buf(), false, None).unwrap();
	assert!(index.is_none());
	assert!(mark(&reservation) > second);
	assert_eq!(fs::read(temp.join(file_name("general"))).unwrap(), before);
}

/// Each preview's text: the shortest URL a selection takes, as an autolink.
fn preview_urls() -> Vec<String> {
	(0..rooms_application::open_graph::MAX_PREVIEWS)
		.map(|n| format!("http://{n}.a/"))
		.collect()
}

/// The widest line history admits, built through the public constructors:
/// a name and text of control characters, which JSON writes six bytes each
/// (chat text refuses none), the most previews, every link and the act at
/// their bounds in characters JSON writes as two, in a thread. Each preview
/// is as short as a URL can be, because its bytes displace text that JSON
/// would write six times.
fn widest_line(id: u64, word: rooms_application::room::place::ThreadWord) -> KeptLine {
	use rooms_application::open_graph::Selection;
	use rooms_application::room::{
		act::{Act, MAX_BODY},
		inbox::MAX_NICK,
		line::MAX_LINE_BYTES,
		links::{LineLink, LineLinks, MAX_LINE_LINKS},
		message::LineId,
		place::Place,
		subject::{LINK_SCHEME, MAX_LINK},
	};
	let escaped = "\"".repeat(MAX_LINK - LINK_SCHEME.len() - 2);
	let ends = ["\"\"", "\"\\", "\\\"", "\\\\"];
	let links = ends.map(|end| LineLink::new("abcdefghijklmnop", &format!("{LINK_SCHEME}{escaped}{end}")).unwrap());
	assert_eq!(links.len(), MAX_LINE_LINKS);
	let on = format!("{LINK_SCHEME}{}", "\"".repeat(MAX_LINK - LINK_SCHEME.len()));
	let urls = preview_urls();
	let shown: String = urls.iter().map(|url| format!("<{url}>")).collect();
	let text = format!("{shown}{}", "\u{1}".repeat(MAX_LINE_BYTES - shown.len()));
	KeptLine {
		id: LineId::new(id).unwrap(),
		from: "\u{1}".repeat(MAX_NICK),
		previews: Selection::new(&text, urls.iter().map(String::as_str)).unwrap(),
		text,
		links: LineLinks::new(links).unwrap(),
		place: Place::In(word),
		act: Some(Act::new(&on, "answer", &[255; MAX_BODY]).unwrap()),
		at: LineId::MAX,
		author: None,
	}
}

/// The most threads a header names, each last heard at `last`.
fn widest_threads(last: u64) -> Threads {
	use rooms_application::room::{message::LineId, place::ThreadWord, threads::MAX_OPEN};
	let last = LineId::new(last).unwrap();
	Threads::restore((0..MAX_OPEN as u128).map(|at| (ThreadWord::from_bits(u128::MAX - at), last))).unwrap()
}

#[test]
fn the_widest_row_and_header_fit_their_bounds() {
	use rooms_application::room::{message::LineId, place::ThreadWord};
	let line = widest_line(LineId::MAX, ThreadWord::from_bits(u128::MAX));
	// The index admits it, so a room can keep it.
	let mut index = Index::default();
	index
		.record("general", std::sync::Arc::new(line.clone()), &Threads::default())
		.unwrap();
	let row = encode_line(&line).len() + 1;
	assert!(row <= history::MAX_ROW_BYTES, "{row} > {}", history::MAX_ROW_BYTES);
	let shown: usize = preview_urls().iter().map(|url| url.len() + "<>".len()).sum();
	let previews = serde_json::to_string(line.previews.urls()).unwrap().len();
	let slack = [
		// previews: the bound holds five 2 KiB URLs at six bytes a byte; this row's are its text's own.
		rooms_application::open_graph::selection_wire::MAX_ENCODED_BYTES - previews,
		// text: each preview's autolink is written a byte a byte, not six.
		(6 - 1) * shown,
		// links: the bound allows a separator after the last link.
		1,
		// act: the bound rounds the verb, its quotes, and separators up to 32 bytes.
		24,
		// place: the bound is a thread opener's `opens:`, and this line is `in:` a thread.
		"opens:".len() - "in:".len(),
	];
	assert_eq!(
		history::MAX_ROW_BYTES - row,
		slack.iter().sum::<usize>(),
		"every other field of the row is at its bound"
	);
	let header = encode_header(LineId::MAX + 1, &widest_threads(LineId::MAX)).len() + 1;
	assert!(
		header <= history::MAX_HEADER_BYTES,
		"{header} > {}",
		history::MAX_HEADER_BYTES
	);
}

#[test]
fn a_room_file_of_the_widest_rows_fits_its_ceiling() {
	use rooms_application::room::{message::LineId, place::ThreadWord};
	let row = encode_line(&widest_line(LineId::MAX, ThreadWord::from_bits(u128::MAX))).len() + 1;
	let header = encode_header(LineId::MAX + 1, &widest_threads(LineId::MAX)).len() + 1;
	let file = (COMPACT_AT - 1) * row + header;
	assert!(
		file <= FILE_BYTES,
		"a full room file of {file} bytes passes {FILE_BYTES}"
	);
}

#[test]
fn a_hex_name_for_a_key_the_percent_form_holds_is_an_unexpected_entry() {
	let temp = Scratch::create("history");
	drop(restore_blocking(temp.to_path_buf()).unwrap());
	// "#garden" in the long form, which file_name never writes for it.
	fs::write(temp.join("=2367617264656e.jsonl"), b"").unwrap();
	let said = restore_blocking(temp.to_path_buf())
		.err()
		.expect("a stray name")
		.to_string();
	assert!(said.contains("no room has that file name"), "{said}");
}

#[test]
fn a_name_an_earlier_build_wrote_is_read_up_to_the_staging_allowance() {
	// An earlier build wrote "#" and every other byte of a key in the percent
	// form. A name that leaves room for a staged rewrite reads as before.
	let earlier = |ascii| format!("%23{}{}.jsonl", "%E4%B8%80".repeat(23), "a".repeat(ascii));
	let longest = history::FILE_NAME_BYTES - history::STAGED_NAME_BYTES;
	assert_eq!(longest, 218, "CHANGELOG.md names this length");
	assert_eq!(earlier(2).len(), longest);
	assert!(room_of_file(&earlier(2)).is_some(), "{}", earlier(2));
	assert_eq!(earlier(3).len(), longest + 1);
	assert_eq!(room_of_file(&earlier(3)), None, "{}", earlier(3));
}

#[test]
fn two_files_of_one_room_name_both_and_the_remedy() {
	let temp = Scratch::create("history");
	let aside = Scratch::create("history-aside");
	drop(restore_blocking(temp.to_path_buf()).unwrap());
	let row = |id| format!("{}\n", encode_line(&kept_as(id, "kept")));
	// A name this server never writes, beside the folded one it does.
	let (stray, kept) = (temp.join(file_name("#Garden")), temp.join(file_name("#garden")));
	fs::write(&stray, row(1)).unwrap();
	fs::write(&kept, format!("{}{}", row(1), row(2))).unwrap();
	let said = restore_blocking(temp.to_path_buf())
		.err()
		.expect("one room in two files")
		.to_string();
	let named = |path: &std::path::Path| fs::canonicalize(path).unwrap().display().to_string();
	assert!(
		said.contains(&format!("room history files {} and {}", named(&stray), named(&kept)))
			&& said.contains("cannot tell which one is the room's")
			&& said.contains("move one of them out of")
			&& !said.contains("starts with no kept lines"),
		"{said}"
	);
	fs::rename(&stray, aside.join(file_name("#Garden"))).unwrap();
	let (_backend, index) = restore_blocking(temp.to_path_buf()).expect("the other file restores");
	assert_eq!(index.read("#garden", 10, None).count(), 2);
}

#[test]
fn a_staged_rewrite_adds_at_most_the_allowance_to_a_room_file_name() {
	let temp = Scratch::create("history");
	let name = file_name(&format!(
		"#{}",
		"\u{4e00}".repeat(rooms_application::server::rooms::MAX_ROOM)
	));
	let (path, file) = rooms_platform::storage::atomic::staged(&temp, &name).unwrap();
	drop(file);
	let staged = path.file_name().unwrap().to_str().unwrap();
	// `.<name>.tmp-<pid>-<n>`: the allowance holds the widest pid and counter.
	let rest = staged
		.strip_prefix(&format!(".{name}.tmp-"))
		.expect("the staged form wraps the name");
	let (pid, counter) = rest.split_once('-').unwrap();
	assert!(pid.parse::<u32>().is_ok() && counter.parse::<u64>().is_ok(), "{staged}");
	assert_eq!(
		history::STAGED_NAME_BYTES,
		".".len() + ".tmp-".len() + u32::MAX.to_string().len() + "-".len() + u64::MAX.to_string().len()
	);
	assert!(name.len() + history::STAGED_NAME_BYTES <= history::FILE_NAME_BYTES);
}

#[test]
fn the_operating_guide_states_the_disk_ceiling() {
	// The guide quotes DISK_BYTES in GiB, rounded up to one decimal.
	let tenths = (DISK_BYTES * 10).div_ceil(1 << 30);
	let stated = format!("kept history takes at most about {}.{} GiB.", tenths / 10, tenths % 10);
	let guide = include_str!("../../../../../../operating.md")
		.split_whitespace()
		.collect::<Vec<_>>()
		.join(" ");
	assert!(
		guide.contains(&stated),
		"apps/rooms/operating.md must say \"{stated}\" for a ceiling of {DISK_BYTES} bytes"
	);
}

#[test]
fn a_room_file_of_the_widest_rows_at_its_row_limit_restores() {
	use rooms_application::room::place::ThreadWord;
	let temp = Scratch::create("history");
	drop(restore_blocking(temp.to_path_buf()).unwrap());
	let path = temp.join(file_name("general"));
	let rows = COMPACT_AT - 1;
	// The rows are numbered below the reservation the first start took.
	let threads = widest_threads(rows as u64);
	let word = threads.iter().next().unwrap().0;
	assert_eq!(word, ThreadWord::from_bits(u128::MAX));
	let mut file = io::BufWriter::new(fs::File::create(&path).unwrap());
	writeln!(file, "{}", encode_header(rows as u64 + 1, &threads)).unwrap();
	for id in 1..=rows as u64 {
		writeln!(file, "{}", encode_line(&widest_line(id, word))).unwrap();
	}
	file.into_inner().unwrap().sync_all().unwrap();
	assert!(fs::metadata(&path).unwrap().len() <= FILE_BYTES as u64);
	let (_backend, index) = restore_blocking(temp.to_path_buf()).expect("a full room file restores");
	assert_eq!(index.read("general", rows, Some(word)).count(), LINES_KEPT);
	assert!(index.threads("general").is_open(word));
}

#[test]
fn a_new_file_keeps_the_threads_of_a_live_room_whose_history_was_evicted() {
	use rooms_application::room::place::{Place, ThreadWord};
	use std::sync::Arc;

	let word = ThreadWord::from_bits(9);
	let temp = Scratch::create("history");
	let (mut backend, mut index) = restore_blocking(temp.to_path_buf()).unwrap();
	let opener = Arc::new(placed(1, &format!("opens:{word}")));
	let recorded = index.record("general", opener, &Threads::default()).unwrap();
	backend.persist(recorded.persist).unwrap();
	let live_threads = index.threads("general");

	// Whole-room eviction removes the history file, but the live room still
	// admits the next reply in that thread.
	backend.persist(index.forget_room("general").unwrap()).unwrap();
	assert!(!temp.join(file_name("general")).exists());
	assert_eq!(live_threads.admit(Place::In(word)), Ok(()));
	let reply = Arc::new(placed(2, &format!("in:{word}")));
	let recorded = index.record("general", reply, &live_threads).unwrap();
	backend.persist(recorded.persist).unwrap();
	drop(backend);

	let (_backend, index) = restore_blocking(temp.to_path_buf()).unwrap();
	assert_eq!(index.threads("general").admit(Place::In(word)), Ok(()));
	assert_eq!(index.read("general", 9, Some(word)).count(), 1);
}
