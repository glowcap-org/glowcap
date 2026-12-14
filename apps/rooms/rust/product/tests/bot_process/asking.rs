//! An ACP agent that asks: the run's ceiling answers a permission request
//! first, a question waits for the turn's askers in a room and a direct
//! conversation alike, and an approval waits for the operator, who reaches
//! it through the operator's reference. A waiting request
//! opens as an entry whose control its answerer calls, the turn says it waits
//! while one is open, and Stop cancels it with the turn.
use super::feed::{calls, hosted, hosting, lines, progress, transcripts};
use super::rig::{HARNESS, Rig, eventually, logged_lines};
use serde_json::{Value, json};

fn serving(permission: &str) -> Value {
	json!({"harness": [HARNESS], "permission": [permission], "extensions": ["installed"]})
}

fn answers(rig: &Rig, conversation: &str) -> Vec<String> {
	logged_lines(&rig.workdir(conversation), "answers.log")
}

/// What the stand-in session logged of each call a reader made.
pub(super) fn settled(rig: &Rig) -> Vec<String> {
	let settled = calls(rig).into_iter().filter(|call| call["call"] == "settle");
	settled.map(|call| call["text"].as_str().unwrap().to_owned()).collect()
}

/// The object hosting the transcript of the `nth` turn, from 1.
pub(super) fn transcript(rig: &Rig, nth: usize) -> u64 {
	eventually("the transcript", || transcripts(rig).get(nth - 1).copied())
}

/// The request entry of the `nth` turn's transcript that waits for its
/// answer, once it is there.
pub(super) fn request(rig: &Rig, nth: usize) -> Value {
	eventually("the request entry", || {
		let object = transcripts(rig).get(nth - 1).copied()?;
		let path = rig.rooms.join(format!("hosted-{object}.json"));
		let state: Value = serde_json::from_slice(&std::fs::read(path).ok()?).ok()?;
		let entries = state["entries"].as_array()?;
		entries
			.iter()
			.find(|entry| entry["content"]["body"].get("request").is_some() && entry["status"] == "active")
			.cloned()
	})
}

pub(super) fn control(entry: &Value) -> u64 {
	entry["content"]["body"]["request"]["control"]["reference"]
		.as_u64()
		.unwrap()
}

pub(super) fn call(rig: &Rig, line: &str) {
	std::fs::write(rig.rooms.join("control-calls"), format!("{line}\n")).unwrap();
}

#[test]
fn a_full_bot_allows_what_its_agent_asks_to_do() {
	let rig = hosting("bot-acp-full-asks");
	let bot = rig.serve(serving("full"), None);
	rig.direct(1, "c1", "ask-run:/etc/hostname");
	rig.wait_for_cursor(1);
	assert_eq!(lines(&rig), ["selected yes"]);
	assert!(bot.stop().success());
}

#[test]
fn a_safe_bot_allows_reading_its_workdir_and_its_operator_approves_the_rest() {
	let rig = hosting("bot-acp-safe-asks");
	let bot = rig.serve(serving("safe"), None);
	rig.direct(1, "c1", "reply:hi");
	rig.wait_for_cursor(1);
	let notes = rig.workdir("c1").join("notes.txt");
	std::fs::write(&notes, "n").unwrap();
	rig.direct(2, "c1", &format!("ask-read:{}", notes.display()));
	rig.wait_for_cursor(2);
	rig.direct(3, "c1", &format!("ask-run:{}", notes.display()));
	let asked = request(&rig, 3);
	assert_eq!(
		(&asked["label"], &asked["status"]),
		(&json!("approval"), &json!("active"))
	);
	let word = &asked["content"]["body"]["request"]["control"]["word"];
	assert_eq!(word, "operate", "only the operator answers it");
	let third = transcript(&rig, 3);
	eventually("the turn saying it waits on its approval", || {
		(progress(&hosted(&rig, third)) == json!("waiting")).then_some(())
	});
	call(
		&rig,
		&format!(r#"{third} {} answer {{"choice":0,"text":""}}"#, control(&asked)),
	);
	rig.wait_for_cursor(3);
	assert_eq!(lines(&rig), ["hi", "selected yes", "selected yes"]);
	let approval = &hosted(&rig, third)["entries"]
		.as_array()
		.unwrap()
		.iter()
		.find(|entry| entry["label"] == "approval")
		.cloned()
		.unwrap();
	assert_eq!(approval["status"], "done");
	rig.room(4, "r1", "ask-color:", true);
	let asked = request(&rig, 4);
	assert_eq!(
		(&asked["label"], &asked["status"]),
		(&json!("question"), &json!("active")),
		"a question in a room waits for whoever asked"
	);
	assert!(answers(&rig, "r1").is_empty());
	assert!(bot.stop().success());
}

#[test]
fn the_asker_answers_a_question_by_its_control_and_an_answer_it_does_not_offer_is_refused() {
	let rig = hosting("bot-acp-question");
	let bot = rig.serve(serving("full"), None);
	rig.direct(1, "c1", "ask-color:");
	let asked = request(&rig, 1);
	assert_eq!(
		(&asked["label"], &asked["status"]),
		(&json!("question"), &json!("active"))
	);
	let number = control(&asked);
	let first = transcript(&rig, 1);
	call(&rig, &format!(r#"{first} {number} answer {{"choice":5,"text":""}}"#));
	eventually("the refusal", || (settled(&rig).len() == 1).then_some(()));
	call(&rig, &format!(r#"{first} {number} answer {{"choice":1,"text":""}}"#));
	rig.wait_for_cursor(1);
	rig.direct(2, "c1", "ask-name:");
	let number = control(&request(&rig, 2));
	call(&rig, &format!("{} {number} decline", transcript(&rig, 2)));
	rig.wait_for_cursor(2);
	assert_eq!(lines(&rig), ["accept blue", "decline"]);
	assert_eq!(
		settled(&rig),
		[
			"answer refused: The request does not offer that answer.",
			"answer done",
			"decline done"
		]
	);
	let answered = &hosted(&rig, first)["entries"]
		.as_array()
		.unwrap()
		.iter()
		.find(|entry| entry["label"] == "question")
		.cloned()
		.unwrap();
	assert_eq!(answered["status"], "done");
	assert_eq!(
		answered["content"]["body"]["request"]["answer"],
		json!({"choice": 1, "text": ""})
	);
	assert!(bot.stop().success());
}

/// A form of two fields asks the first, then, once its asker answers, the
/// second, and the agent reads one answer holding both.
#[test]
fn a_form_is_asked_one_field_at_a_time_and_answered_once() {
	let rig = hosting("bot-acp-form");
	let bot = rig.serve(serving("full"), None);
	rig.direct(1, "c1", "ask-form:");
	let first = request(&rig, 1);
	let prompt = |entry: &Value| entry["content"]["body"]["request"]["prompt"].clone();
	assert_eq!(prompt(&first), "Describe the release\n\nWhich color?");
	let turn = transcript(&rig, 1);
	call(
		&rig,
		&format!(r#"{turn} {} answer {{"choice":0,"text":""}}"#, control(&first)),
	);
	let second = eventually("the second question", || {
		let asked = request(&rig, 1);
		(control(&asked) != control(&first)).then_some(asked)
	});
	assert_eq!(prompt(&second), "Name the release");
	assert!(answers(&rig, "c1").is_empty(), "the agent has no answer yet");
	call(
		&rig,
		&format!(r#"{turn} {} answer {{"choice":null,"text":"v1"}}"#, control(&second)),
	);
	rig.wait_for_cursor(1);
	assert_eq!(answers(&rig, "c1"), [r#"accept {"a_color":"red","b_name":"v1"}"#]);
	assert_eq!(settled(&rig), ["answer done", "answer done"]);
	assert!(bot.stop().success());
}

#[test]
fn stop_cancels_a_question_that_waits() {
	let rig = hosting("bot-acp-stop-asking");
	let bot = rig.serve(serving("full"), None);
	rig.direct(1, "c1", "ask-color:");
	request(&rig, 1);
	call(&rig, &format!("{} 1 stop", transcript(&rig, 1)));
	rig.wait_for_cursor(1);
	assert_eq!(answers(&rig, "c1"), ["cancel"]);
	assert_eq!(lines(&rig), [""], "the stopped turn said nothing");
	assert!(bot.stop().success());
}
