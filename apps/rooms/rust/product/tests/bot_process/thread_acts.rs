//! Acts said in the bot's thread: an asker stops the turn or answers its
//! question, any member changes a setting, and an act that names a link the
//! bot did not mint, or that a member who did not ask the turn makes, does
//! nothing. In a direct conversation the other member's act is an asker's.
use super::feed::{hosting, lines};
use super::rig::{Rig, cancels, eventually};
use super::thread_lines::{acp, link, opened, said_in};
use serde_json::{Value, json};

pub(super) fn act(rig: &Rig, at: u64, from: &str, on: &str, verb: &str, body: &str, word: &str) {
	rig.push(json!({"at": at, "conversation": "r1", "kind": "room", "sender": from,
		"text": "", "in": word, "mentions": {"member": false},
		"act": {"on": on, "verb": verb, "body": body}}));
}

fn read(path: std::path::PathBuf) -> String {
	std::fs::read_to_string(path).unwrap_or_default()
}

/// A room whose thread is open and whose second turn, asked by ann from the
/// thread, runs `directive`. Returns the thread's word and the second turn's
/// link.
fn working(rig: &Rig, directive: &str) -> (String, String) {
	rig.room(1, "r1", "reply:one", true);
	rig.wait_for_cursor(1);
	let word = opened(rig);
	said_in(rig, 2, "ann", directive, &word);
	let on = link(rig, 2);
	(word, on)
}

fn log_says(rig: &Rig, what: &str) {
	eventually("the log's reason", || rig.log().contains(what).then_some(()));
}

#[test]
fn an_asker_stops_the_turn_and_another_member_cannot() {
	let rig = hosting("bot-thread-stop");
	let bot = rig.serve(acp(), None);
	let (word, on) = working(&rig, "wait-file:never");
	let workdir = rig.workdir("r1");
	eventually("the turn to start", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	act(&rig, 3, "bob", &on, "stop", "", &word);
	log_says(&rig, "its sender is not one who asked the turn");
	assert_eq!(cancels(&workdir), 0, "a member who did not ask stopped the turn");
	act(&rig, 4, "ann", &on, "stop", "", &word);
	eventually("the cancel", || (cancels(&workdir) == 1).then_some(()));
	assert!(bot.stop().success());
}

#[test]
fn an_act_that_names_a_link_the_bot_did_not_mint_is_ignored() {
	let rig = hosting("bot-thread-foreign");
	let bot = rig.serve(acp(), None);
	let (word, on) = working(&rig, "wait-file:never");
	// A link of the same form that names an object the bot never hosted.
	let foreign = on.replace("hosted-", "hosted-9");
	let workdir = rig.workdir("r1");
	eventually("the turn to start", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	act(&rig, 3, "ann", &foreign, "stop", "", &word);
	log_says(&rig, "it names no turn the bot has open");
	assert_eq!(cancels(&workdir), 0);
	assert!(bot.stop().success());
}

#[test]
fn an_asker_answers_the_agents_question_by_an_act() {
	let rig = hosting("bot-thread-answer");
	let bot = rig.serve(acp(), None);
	let (word, on) = working(&rig, "ask-color:");
	let step = eventually("the question", || {
		let object = super::feed::transcripts(&rig).get(1).copied()?;
		let state: Value =
			serde_json::from_slice(&std::fs::read(rig.rooms.join(format!("hosted-{object}.json"))).ok()?).ok()?;
		state["entries"]
			.as_array()?
			.iter()
			.find(|entry| entry["content"]["body"].get("request").is_some())
			.map(|entry| entry["id"].clone())
	});
	let body = json!({"entry": step, "answer": {"choice": 1, "text": ""}}).to_string();
	act(&rig, 3, "bob", &on, "answer", &body, &word);
	log_says(&rig, "its sender is not one who asked the turn");
	assert!(read(rig.workdir("r1").join("answers.log")).is_empty());
	act(&rig, 4, "ann", &on, "answer", &body, &word);
	eventually("the answer", || {
		read(rig.workdir("r1").join("answers.log"))
			.contains("accept blue")
			.then_some(())
	});
	rig.wait_for_cursor(4);
	assert!(bot.stop().success());
	assert_eq!(lines(&rig), ["one", "accept blue"]);
}

#[test]
fn any_member_changes_a_setting() {
	let rig = hosting("bot-thread-set");
	let bot = rig.serve(acp(), None);
	let (word, on) = working(&rig, "wait-file:never");
	let workdir = rig.workdir("r1");
	eventually("the turn to start", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	act(&rig, 3, "bob", &on, "set", r#"{"id":"model","value":"large"}"#, &word);
	eventually("the setting", || {
		(read(workdir.join("set.log")) == "model \"large\"\n").then_some(())
	});
	assert!(bot.stop().success());
}

#[test]
fn in_a_direct_conversation_the_other_member_stops_the_turn() {
	let rig = hosting("bot-direct-stop");
	let bot = rig.serve(acp(), None);
	rig.direct(1, "c1", "wait-file:never");
	let workdir = rig.workdir("c1");
	eventually("the turn to start", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	let on = link(&rig, 1);
	rig.push(json!({"at": 2, "conversation": "c1", "kind": "direct", "text": "",
		"act": {"on": on, "verb": "stop", "body": ""}}));
	eventually("the cancel", || (cancels(&workdir) == 1).then_some(()));
	rig.wait_for_cursor(2);
	assert!(bot.stop().success());
}

#[test]
fn an_approval_is_not_answered_by_an_act() {
	let rig = hosting("bot-thread-approval");
	let mut safe = acp();
	safe["permission"] = json!(["safe"]);
	let bot = rig.serve(safe, None);
	let (word, on) = working(&rig, "ask-run:/etc/hostname");
	let step = eventually("the approval", || {
		let object = super::feed::transcripts(&rig).get(1).copied()?;
		let state: Value =
			serde_json::from_slice(&std::fs::read(rig.rooms.join(format!("hosted-{object}.json"))).ok()?).ok()?;
		state["entries"]
			.as_array()?
			.iter()
			.find(|entry| entry["content"]["body"].get("request").is_some())
			.map(|entry| entry["id"].clone())
	});
	let body = json!({"entry": step, "answer": {"choice": 0, "text": ""}}).to_string();
	act(&rig, 3, "ann", &on, "answer", &body, &word);
	log_says(&rig, "approvals are answered by the operator's controls");
	assert!(read(rig.workdir("r1").join("answers.log")).is_empty());
	assert!(bot.stop().success());
}

/// A setting belongs to the agent's session, so a member changes it while no
/// turn runs, naming the link of an agent line whose turn ended.
#[test]
fn a_member_changes_a_setting_while_no_turn_runs() {
	let rig = hosting("bot-thread-set-idle");
	let bot = rig.serve(acp(), None);
	rig.room(1, "r1", "reply:one", true);
	rig.wait_for_cursor(1);
	let word = opened(&rig);
	let on = link(&rig, 1);
	eventually("the answer", || (lines(&rig) == ["one"]).then_some(()));
	act(&rig, 2, "bob", &on, "set", r#"{"id":"model","value":"large"}"#, &word);
	let workdir = rig.workdir("r1");
	eventually("the setting", || {
		(read(workdir.join("set.log")) == "model \"large\"\n").then_some(())
	});
	assert!(bot.stop().success());
}
