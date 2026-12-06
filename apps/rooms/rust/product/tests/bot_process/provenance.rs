//! A turn names the lines that asked it, and the transcript it hosts names the
//! line each of its person entries came from, as the session numbered them.
use super::feed::{all_calls, hosted, hosting, hosts, transcripts};
use super::rig::{HARNESS, Rig, eventually};
use rooms_application::room::author::Author;
use serde_json::{Value, json};

fn acp() -> Value {
	json!({"harness": [HARNESS], "permission": ["full"], "extensions": ["installed"]})
}

/// What a transcript says its person entries came from, in order.
fn asked(transcript: &Value) -> Vec<(String, Value)> {
	transcript["entries"]
		.as_array()
		.unwrap()
		.iter()
		.filter(|entry| entry["voice"] == "person")
		.map(|entry| (entry["title"].as_str().unwrap().to_owned(), entry["said"].clone()))
		.collect()
}

/// Transcript `n` once it holds `count` person entries.
fn with_asks(rig: &Rig, n: u64, count: usize) -> Value {
	eventually("the person entries", || {
		Some(hosted(rig, n)).filter(|transcript| asked(transcript).len() == count)
	})
}

fn said(id: u64, from: &str, at: u64) -> Value {
	json!({"id": id, "from": from, "at": at})
}

fn room_said(id: u64, from: &str, at: u64, author: Author) -> Value {
	json!({"id": id, "from": from, "at": at, "author": author})
}

fn author(line: &Value) -> Author {
	serde_json::from_value(line["author"].clone()).expect("a room line names its author")
}

/// Append a room line from `sender` that mentions the bot.
fn room_from(rig: &Rig, at: u64, sender: &str, text: &str) {
	rig.push(json!({"at": at, "conversation": "r1", "kind": "room", "sender": sender,
		"text": text, "mentions": {"member": true}}));
}

/// The object a call `name` logged with `text`, once it is there.
fn object(rig: &Rig, name: &str, text: &str) -> u64 {
	eventually(name, || {
		let calls = all_calls(rig);
		let call = calls.iter().find(|call| call["call"] == name && call["text"] == text)?;
		call["base"].as_u64()
	})
}

#[test]
fn a_room_turn_asked_by_two_members_names_both_lines_in_the_order_they_were_said() {
	let rig = hosts(Rig::driven("bot-provenance-room"));
	let bot = rig.serve(json!({}), None);
	room_from(&rig, 1, "ann", "wait-file:first");
	let workdir = rig.workdir("r1");
	eventually("the first turn to start", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	room_from(&rig, 2, "bo", "and another thing");
	room_from(&rig, 3, "ann", "reply:both seen");
	eventually("both lines to be held in one turn behind the first", || {
		let status = rig.status()["status"].clone();
		(status["open_turns"] == 2 && status["queued"] == 0).then_some(())
	});
	std::fs::write(workdir.join("release"), "").unwrap();
	rig.wait_for_replies(2);
	rig.wait_for_cursor(3);
	assert!(bot.stop().success(), "the bot exited with a failure");
	let second = with_asks(&rig, transcripts(&rig)[1], 2);
	let first = with_asks(&rig, transcripts(&rig)[0], 1);
	let first_asks = asked(&first);
	let second_asks = asked(&second);
	let ann = author(&first_asks[0].1);
	let bo = author(&second_asks[0].1);
	assert_ne!(ann, bo, "distinct seats have distinct authors");
	assert_eq!(
		second_asks,
		[
			("and another thing".to_owned(), room_said(2, "bo", 2, bo)),
			("reply:both seen".to_owned(), room_said(3, "ann", 3, ann)),
		]
	);
	assert_eq!(
		first_asks,
		[("wait-file:first".to_owned(), room_said(1, "ann", 1, ann))]
	);
	assert_eq!(second["head"]["room_askers"], json!([bo, ann]));
}

#[test]
fn a_line_that_steers_a_running_turn_is_an_entry_with_its_own_line() {
	let rig = hosting("bot-provenance-steer");
	let bot = rig.serve(acp(), None);
	room_from(&rig, 1, "ann", "wait-file:both seen");
	let workdir = rig.workdir("r1");
	eventually("the turn to start", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	room_from(&rig, 2, "ann", "and another thing");
	eventually("the line to be steered into the turn", || {
		std::fs::read_to_string(workdir.join("steered.txt")).ok()
	});
	let transcript = with_asks(&rig, transcripts(&rig)[0], 2);
	let asks = asked(&transcript);
	let ann = author(&asks[0].1);
	assert_eq!(
		asks,
		[
			("wait-file:both seen".to_owned(), room_said(1, "ann", 1, ann)),
			("and another thing".to_owned(), room_said(2, "ann", 2, ann)),
		]
	);
	assert_eq!(transcript["head"]["room_askers"], json!([ann]));
	std::fs::write(workdir.join("release"), "").unwrap();
	rig.wait_for_replies(1);
	assert!(bot.stop().success(), "the bot exited with a failure");
}

#[test]
fn a_direct_turn_names_the_peers_number_and_a_line_the_peer_did_not_number_names_none() {
	let rig = hosting("bot-provenance-direct");
	let bot = rig.serve(acp(), None);
	rig.push(json!({"at": 5, "conversation": "c1", "kind": "direct", "peer": "zed", "text": "reply:hi"}));
	rig.wait_for_cursor(5);
	rig.wait_for_replies(1);
	let thread = object(&rig, "open", "thread");
	let listed = eventually("the thread's turn", || {
		Some(hosted(&rig, thread)).filter(|state| state["turns"].as_array().is_some_and(|turns| turns.len() == 1))
	});
	assert_eq!(
		listed["turns"][0]["asked"],
		json!({"lines": {"lines": [said(5, "zed", 5)]}})
	);
	let first = with_asks(&rig, transcripts(&rig)[0], 1);
	assert_eq!(asked(&first), [("reply:hi".to_owned(), said(5, "zed", 5))]);
	// The bot's own direct line is numbered by its author, the bot.
	names_the_agent_line(&rig, &listed["turns"][0]["line"]);
	rig.push(json!({"at": 6, "conversation": "c1", "kind": "direct", "unnumbered": true, "text": "reply:again"}));
	rig.wait_for_cursor(6);
	rig.wait_for_replies(2);
	let second = with_asks(&rig, transcripts(&rig)[1], 1);
	assert_eq!(asked(&second), [("reply:again".to_owned(), Value::Null)]);
	let listed = eventually("the second turn", || {
		Some(hosted(&rig, thread)).filter(|state| state["turns"].as_array().is_some_and(|turns| turns.len() == 2))
	});
	assert_eq!(listed["turns"][1]["asked"], json!({"lines": {"lines": []}}));
	assert!(bot.stop().success(), "the bot exited with a failure");
}

#[test]
fn a_room_turn_names_the_agent_line_that_links_it() {
	let rig = hosting("bot-provenance-agent-line");
	let bot = rig.serve(acp(), None);
	room_from(&rig, 1, "ann", "reply:hi");
	rig.wait_for_replies(1);
	rig.wait_for_cursor(1);
	let thread = object(&rig, "open", "thread");
	let listed = eventually("the thread's turn", || {
		Some(hosted(&rig, thread)).filter(|state| state["turns"].as_array().is_some_and(|turns| turns.len() == 1))
	});
	names_the_agent_line(&rig, &listed["turns"][0]["line"]);
	assert!(bot.stop().success(), "the bot exited with a failure");
}

/// `line` is the one the agent posted, which its reply rewrites: the bot's
/// nick, its clock, and the number the session kept the line under.
fn names_the_agent_line(rig: &Rig, line: &Value) {
	assert_eq!(line["from"], "bot");
	assert!(line["at"].as_u64().is_some_and(|at| at > 0), "{line}");
	let row: Value = serde_json::from_str(
		std::fs::read_to_string(rig.rooms.join("lines.jsonl"))
			.unwrap()
			.lines()
			.next()
			.unwrap(),
	)
	.unwrap();
	assert_eq!(line["id"], row["number"]);
}
