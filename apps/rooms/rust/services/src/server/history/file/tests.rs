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
	backend.append("general", &kept_as(1, "one"), None, None).unwrap();
	backend.append("general", &kept_as(2, "two"), None, None).unwrap();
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
		.append("general", &placed(1, &format!("opens:{word}")), None, None)
		.unwrap();
	backend
		.append("general", &placed(2, &format!("in:{word}")), None, None)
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
fn history_an_earlier_rooms_wrote_names_the_directory_to_move_aside() {
	let temp = Scratch::create("history");
	fs::write(
		temp.join(file_name("general")),
		"{\"version\":1,\"from\":\"ada\",\"text\":\"x\",\"at\":7}\n",
	)
	.unwrap();
	let refused = restore_blocking(temp.to_path_buf())
		.err()
		.expect("an earlier row is refused");
	let said = refused.to_string();
	assert!(
		said.contains("predates durable line numbers")
			&& said.contains(&format!("move {} aside", fs::canonicalize(&*temp).unwrap().display())),
		"names the remedy: {said}"
	);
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
	backend.append("general", &kept_as(1, "first"), None, None).unwrap();
	backend.append("general", &kept_as(2, "second"), None, None).unwrap();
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
			.append("general", &kept_as(next, "following"), None, None)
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
	backend.append("general", &kept_as(first, "kept"), None, None).unwrap();
	let second = mark(&reservation);
	assert!(second > first);
	drop(backend);

	let before = fs::read(temp.join(file_name("general"))).unwrap();
	let Opened { index, .. } = open_blocking(temp.to_path_buf(), false, None).unwrap();
	assert!(index.is_none());
	assert!(mark(&reservation) > second);
	assert_eq!(fs::read(temp.join(file_name("general"))).unwrap(), before);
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
