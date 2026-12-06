//! The bot's thread: the first agent line of a room conversation opens it
//! under a word the bot keeps across restarts, every line said in it reaches
//! the bot with or without a mention, and a line from someone who asked the
//! working turn steers that turn, whether it is said in a room's thread or
//! in a direct conversation, with or without files. A line in the session
//! that opens with a command the agent offers reaches the agent as written.
use super::feed::{hosting, lines};
use super::rig::{HARNESS, Rig, eventually};
use serde_json::{Value, json};

pub(super) fn acp() -> Value {
	json!({"harness": [HARNESS], "permission": ["full"], "extensions": ["installed"]})
}

/// A room line `from` says at `at` in the thread `word`, which mentions nobody.
pub(super) fn said_in(rig: &Rig, at: u64, from: &str, text: &str, word: &str) {
	rig.push(json!({"at": at, "conversation": "r1", "kind": "room", "sender": from,
		"text": text, "in": word, "mentions": {"member": false}}));
}

/// Every line the stand-in session holds, with its rewrites applied.
pub(super) fn book(rig: &Rig) -> Vec<Value> {
	let text = std::fs::read_to_string(rig.rooms.join("lines.jsonl")).unwrap_or_default();
	let mut held: Vec<Value> = Vec::new();
	for row in text.lines().map(|line| serde_json::from_str::<Value>(line).unwrap()) {
		match row["rewrote"].as_u64() {
			Some(number) => {
				if let Some(line) = held.iter_mut().find(|line| line["number"] == number) {
					line["text"] = row["text"].clone();
				}
			}
			None => held.push(row),
		}
	}
	held
}

/// The word of the thread the bot opened, once it has.
pub(super) fn opened(rig: &Rig) -> String {
	eventually("the thread's opening line", || {
		book(rig)
			.iter()
			.find_map(|line| line["place"].as_str()?.strip_prefix("opens:").map(str::to_owned))
	})
}

/// The places of the lines the bot said, in order, empty for the main stream.
pub(super) fn places(rig: &Rig) -> Vec<String> {
	book(rig)
		.iter()
		.map(|line| line["place"].as_str().unwrap_or_default().to_owned())
		.collect()
}

/// The link the `nth` agent line carries, from 1: what an act names.
pub(super) fn link(rig: &Rig, nth: usize) -> String {
	eventually("the agent line's link", || {
		let line = book(rig)
			.into_iter()
			.filter(|line| line.get("links").is_some())
			.nth(nth - 1)?;
		let mut found = Vec::new();
		strings(&line["links"], &mut found);
		found.into_iter().find(|text| text.contains("stand-in"))
	})
}

fn strings(value: &Value, found: &mut Vec<String>) {
	match value {
		Value::String(text) => found.push(text.clone()),
		Value::Array(items) => items.iter().for_each(|item| strings(item, found)),
		Value::Object(fields) => fields.values().for_each(|item| strings(item, found)),
		_ => {}
	}
}

fn read(path: std::path::PathBuf) -> String {
	std::fs::read_to_string(path).unwrap_or_default()
}

/// The first agent line of a room conversation opens the thread under a word
/// that a restart keeps. A later turn asked from the thread answers in it,
/// and one asked by a mention answers in the main stream with a line that
/// opens the same thread again.
#[test]
fn the_first_agent_line_opens_a_thread_whose_word_survives_a_restart() {
	let rig = hosting("bot-thread-opens");
	let bot = rig.serve(acp(), None);
	rig.room(1, "r1", "reply:one", true);
	rig.wait_for_cursor(1);
	let word = opened(&rig);
	assert_eq!(word.len(), 32, "{word}");
	assert!(bot.stop().success());
	let bot = rig.serve(acp(), None);
	said_in(&rig, 2, "ann", "reply:two", &word);
	rig.wait_for_cursor(2);
	eventually("the thread's answer", || (lines(&rig) == ["one", "two"]).then_some(()));
	rig.room(3, "r1", "reply:three", true);
	rig.wait_for_cursor(3);
	eventually("the mention's answer", || {
		(lines(&rig) == ["one", "two", "three"]).then_some(())
	});
	assert!(bot.stop().success());
	assert_eq!(lines(&rig), ["one", "two", "three"]);
	assert_eq!(
		places(&rig),
		[format!("opens:{word}"), format!("in:{word}"), format!("opens:{word}")],
		"an opening, an answer in the thread, and a main-stream answer that opens it again"
	);
}

/// A line in a thread the bot does not keep is ignored, and one in its own
/// thread starts a turn without naming the bot.
#[test]
fn a_thread_line_starts_a_turn_and_a_line_in_another_thread_is_ignored() {
	let rig = hosting("bot-thread-ignored");
	let bot = rig.serve(acp(), None);
	rig.room(1, "r1", "reply:one", true);
	rig.wait_for_cursor(1);
	let word = opened(&rig);
	let other = "0".repeat(32);
	rig.push(json!({"at": 2, "conversation": "r1", "kind": "room", "sender": "ann",
		"text": "reply:elsewhere", "in": other, "mentions": {"member": true}}));
	rig.wait_for_cursor(2);
	said_in(&rig, 3, "ann", "reply:here", &word);
	rig.wait_for_cursor(3);
	eventually("the thread's answer", || (lines(&rig) == ["one", "here"]).then_some(()));
	assert!(bot.stop().success());
	assert_eq!(lines(&rig), ["one", "here"], "a line of another thread was answered");
}

/// Someone who asked the working turn steers it from the thread, and another
/// member's line waits for a turn of its own.
#[test]
fn an_askers_thread_line_steers_the_turn_and_another_members_queues() {
	let rig = hosting("bot-thread-steer");
	let bot = rig.serve(acp(), None);
	rig.room(1, "r1", "reply:one", true);
	rig.wait_for_cursor(1);
	let word = opened(&rig);
	let workdir = rig.workdir("r1");
	said_in(&rig, 2, "ann", "wait-file:both seen", &word);
	eventually("the turn to start", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	said_in(&rig, 3, "ann", "and another thing", &word);
	let steered = eventually("the line to steer the turn", || {
		Some(read(workdir.join("steered.txt"))).filter(|text| !text.is_empty())
	});
	assert!(steered.contains("and another thing"), "{steered}");
	said_in(&rig, 4, "bob", "reply:bob asks", &word);
	assert!(
		!read(workdir.join("steered.txt")).contains("bob asks"),
		"a line from one who did not ask the turn steered it"
	);
	std::fs::write(workdir.join("release"), "").unwrap();
	eventually("both turns to answer", || {
		(lines(&rig) == ["one", "both seen", "bob asks"]).then_some(())
	});
	assert!(bot.stop().success());
	assert_eq!(lines(&rig), ["one", "both seen", "bob asks"]);
}

/// In a direct conversation the other member always asked, so a line said
/// while the turn works steers it, and a line with a file names the file,
/// which is saved in the working directory before the agent hears of it.
#[test]
fn a_line_with_a_file_steers_the_working_turn_and_names_the_saved_file() {
	let rig = hosting("bot-thread-steer-file");
	let bot = rig.serve(acp(), None);
	rig.direct(1, "c1", "wait-file:read it");
	let workdir = rig.workdir("c1");
	eventually("the turn to start", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	std::fs::create_dir(rig.rooms.join("files")).unwrap();
	std::fs::write(rig.rooms.join("files").join("t-0"), "the file").unwrap();
	rig.push(
		json!({"at": 2, "conversation": "c1", "kind": "direct", "text": "see this",
		"files": [{"token": "t", "index": 0, "name": "note.txt", "mime": "text/plain",
		"size": 8, "width": 0, "height": 0}]}),
	);
	let steered = eventually("the line to steer the turn", || {
		Some(read(workdir.join("steered.txt"))).filter(|text| !text.is_empty())
	});
	assert!(
		steered.contains("see this") && steered.contains("note.txt"),
		"{steered}"
	);
	let saved = steered
		.split(|c: char| c.is_whitespace() || c == '"')
		.find(|word| word.starts_with("inbox/"))
		.unwrap_or_else(|| panic!("no saved path in {steered}"))
		.trim_end_matches([',', '.', ')'])
		.to_owned();
	assert_eq!(read(workdir.join(&saved)), "the file", "{saved}");
	std::fs::write(workdir.join("release"), "").unwrap();
	rig.wait_for_cursor(2);
	assert!(bot.stop().success());
	assert_eq!(lines(&rig), ["read it"], "the steered line got a turn of its own");
}

/// A line in the session that opens with a command the agent offers is a
/// turn of its own, asked as written, so the agent runs its command. A slash
/// the agent does not offer, such as an action line, is asked as any line is.
#[test]
fn a_line_that_opens_with_the_agents_command_reaches_it_as_written() {
	let rig = hosting("bot-thread-command");
	let bot = rig.serve(acp(), None);
	rig.room(1, "r1", "reply:one", true);
	rig.wait_for_cursor(1);
	let word = opened(&rig);
	let prompt = rig.workdir("r1").join("prompt.txt");
	said_in(&rig, 2, "ann", "/review the retry loop", &word);
	rig.wait_for_cursor(2);
	eventually("the command to reach the agent", || {
		(read(prompt.clone()) == "/review the retry loop").then_some(())
	});
	rig.direct(3, "c1", "/me waves");
	rig.wait_for_cursor(3);
	let asked = eventually("the action line to reach the agent", || {
		Some(read(rig.workdir("c1").join("prompt.txt"))).filter(|text| !text.is_empty())
	});
	assert_ne!(asked, "/me waves", "a command the agent does not offer went as written");
	assert!(asked.contains("/me waves"), "{asked}");
	assert!(bot.stop().success());
}
