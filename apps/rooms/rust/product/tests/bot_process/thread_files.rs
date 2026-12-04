//! A line in the bot's thread that carries only files is a request like any
//! other: it starts a turn, and it steers the working turn of the member who
//! sent it, with the files saved in the turn's inbox.
use super::feed::{hosting, lines};
use super::rig::{Rig, eventually};
use super::thread_lines::{acp, opened, said_in};
use serde_json::json;

fn read(path: std::path::PathBuf) -> String {
	std::fs::read_to_string(path).unwrap_or_default()
}

/// A room line `from` says in the thread `word` with one file and no text.
fn files_in(rig: &Rig, at: u64, from: &str, word: &str) {
	std::fs::create_dir_all(rig.rooms.join("files")).unwrap();
	std::fs::write(rig.rooms.join("files").join("t-0"), "the file").unwrap();
	rig.push(json!({"at": at, "conversation": "r1", "kind": "room", "sender": from,
		"text": "", "in": word, "mentions": {"member": false},
		"files": [{"token": "t", "index": 0, "name": "note.txt", "mime": "text/plain",
		"size": 8, "width": 0, "height": 0}]}));
}

#[test]
fn a_thread_line_with_only_files_starts_a_turn() {
	let rig = hosting("bot-thread-files-trigger");
	let bot = rig.serve(acp(), None);
	rig.room(1, "r1", "reply:one", true);
	rig.wait_for_cursor(1);
	let word = opened(&rig);
	files_in(&rig, 2, "ann", &word);
	rig.wait_for_cursor(2);
	eventually("the files' turn to answer", || (lines(&rig).len() == 2).then_some(()));
	assert!(bot.stop().success());
}

#[test]
fn a_thread_line_with_only_files_steers_the_working_turn_of_its_sender() {
	let rig = hosting("bot-thread-files-steer");
	let bot = rig.serve(acp(), None);
	rig.room(1, "r1", "reply:one", true);
	rig.wait_for_cursor(1);
	let word = opened(&rig);
	let workdir = rig.workdir("r1");
	said_in(&rig, 2, "ann", "wait-file:read it", &word);
	eventually("the turn to start", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	files_in(&rig, 3, "ann", &word);
	let steered = eventually("the files to steer the turn", || {
		Some(read(workdir.join("steered.txt"))).filter(|text| !text.is_empty())
	});
	assert!(steered.contains("note.txt"), "{steered}");
	std::fs::write(workdir.join("release"), "").unwrap();
	rig.wait_for_cursor(3);
	assert!(bot.stop().success());
	assert_eq!(
		lines(&rig),
		["one", "read it"],
		"the steering line got a turn of its own"
	);
}
