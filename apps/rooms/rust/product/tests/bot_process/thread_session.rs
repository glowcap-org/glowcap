//! The agent session a conversation's thread object shows outlives each of
//! its processes: a process the bot closes on its idle bound leaves the
//! object open, the next turn's process reports into it, and it ends only
//! when the bot stops. The object names the room thread word it answers in,
//! and a resumed session reports its settings as a new one does.
use super::feed::{all_calls, hosted, hosting};
use super::rig::{Rig, eventually};
use super::thread_acts::act;
use super::thread_lines::{acp, link, opened};
use serde_json::Value;

fn read(path: std::path::PathBuf) -> String {
	std::fs::read_to_string(path).unwrap_or_default()
}

/// The objects the session hosted as threads, in the order hosted.
fn threads(rig: &Rig) -> Vec<u64> {
	all_calls(rig)
		.iter()
		.filter(|call| call["call"] == "open" && call["text"] == "thread")
		.filter_map(|call| call["base"].as_u64())
		.collect()
}

fn withdrawn(rig: &Rig, n: u64) -> bool {
	all_calls(rig)
		.iter()
		.any(|call| call["call"] == "withdraw" && call["base"] == n)
}

#[test]
fn an_idle_close_leaves_the_session_standing_and_the_next_turn_reports_into_it() {
	let rig = hosting("bot-thread-idle");
	rig.idle_ms.set(Some(300));
	let bot = rig.serve(acp(), None);
	rig.direct(1, "c1", "reply:one");
	rig.wait_for_cursor(1);
	let workdir = rig.workdir("c1");
	eventually("the idle process to close its session", || {
		(!read(workdir.join("closed.log")).is_empty()).then_some(())
	});
	let thread = threads(&rig)[0];
	assert_eq!(
		hosted(&rig, thread)["status"],
		"open",
		"an idle close ended the session"
	);
	assert!(!withdrawn(&rig, thread));
	rig.direct(2, "c1", "reply:two");
	rig.wait_for_cursor(2);
	assert_eq!(
		read(workdir.join("runs.log")).lines().count(),
		2,
		"no process started again"
	);
	assert_eq!(threads(&rig), [thread], "the next process showed another object");
	let state = hosted(&rig, thread);
	assert_eq!(state["status"], "open");
	assert_eq!(state["turns"].as_array().unwrap().len(), 2, "{state}");
	assert!(bot.stop().success(), "the bot exited with a failure");
	let ends = all_calls(&rig)
		.iter()
		.filter(|call| call["call"] == "change" && call["base"] == thread)
		.filter(|call| call["text"].as_str().is_some_and(|text| text.contains("closed")))
		.count();
	assert_eq!(ends, 1, "the bot's stop ends the session once");
	assert!(withdrawn(&rig, thread));
}

#[test]
fn a_rooms_thread_names_its_word_and_a_direct_conversations_names_none() {
	let rig = hosting("bot-thread-word");
	let bot = rig.serve(acp(), None);
	rig.room(1, "r1", "reply:one", true);
	rig.wait_for_cursor(1);
	let word = opened(&rig);
	rig.direct(2, "c1", "reply:two");
	rig.wait_for_cursor(2);
	let threads = threads(&rig);
	assert_eq!(hosted(&rig, threads[0])["word"], word);
	assert_eq!(hosted(&rig, threads[1])["word"], Value::Null);
	assert!(bot.stop().success(), "the bot exited with a failure");
}

#[test]
fn a_refused_thread_word_is_published_on_the_next_turn() {
	let rig = hosting("bot-thread-word-retry");
	std::fs::write(rig.rooms.join("thread-change-faults"), "unreachable\n").unwrap();
	let bot = rig.serve(acp(), None);
	rig.room(1, "r1", "reply:one", true);
	rig.wait_for_cursor(1);
	let word = opened(&rig);
	assert!(rig.log().contains("the agent's session could not name its thread"));
	let thread = threads(&rig)[0];
	assert_eq!(hosted(&rig, thread)["word"], Value::Null);

	rig.room(2, "r1", "reply:two", true);
	rig.wait_for_cursor(2);
	assert_eq!(threads(&rig), [thread]);
	assert_eq!(hosted(&rig, thread)["word"], word);
	assert!(bot.stop().success());
}

#[test]
fn a_resumed_session_reports_its_settings_and_context_as_a_new_one_does() {
	let rig = hosting("bot-thread-resume-report");
	let bot = rig.serve(acp(), None);
	rig.direct(1, "c1", "reply:one");
	rig.wait_for_cursor(1);
	assert!(bot.stop().success(), "the bot exited with a failure");
	let bot = rig.serve(acp(), None);
	rig.direct(2, "c1", "reply:two");
	rig.wait_for_cursor(2);
	let resumed = eventually("the resumed session's thread", || threads(&rig).get(1).copied());
	let state = eventually("the settings it reports", || {
		Some(hosted(&rig, resumed)).filter(|state| !state["context"].is_null())
	});
	assert_eq!(state["settings"][0]["value"]["choice"]["current"], "small");
	assert_eq!(state["commands"][0]["name"], "review");
	assert!(bot.stop().success(), "the bot exited with a failure");
}

#[test]
fn a_setting_changed_on_a_parked_session_starts_its_process_and_applies() {
	let rig = hosting("bot-thread-set-parked");
	rig.idle_ms.set(Some(300));
	let bot = rig.serve(acp(), None);
	rig.room(1, "r1", "reply:one", true);
	rig.wait_for_cursor(1);
	let word = opened(&rig);
	let on = link(&rig, 1);
	let workdir = rig.workdir("r1");
	eventually("the idle process to close its session", || {
		(!read(workdir.join("closed.log")).is_empty()).then_some(())
	});
	let thread = threads(&rig)[0];
	act(&rig, 2, "bob", &on, "set", r#"{"id":"model","value":"large"}"#, &word);
	eventually("the setting", || {
		(read(workdir.join("set.log")) == "model \"large\"\n").then_some(())
	});
	let state = eventually("the thread to report the agent's answer", || {
		Some(hosted(&rig, thread)).filter(|state| state["settings"][0]["value"]["choice"]["current"] == "large")
	});
	assert_eq!(state["status"], "open");
	assert_eq!(
		read(workdir.join("runs.log")).lines().count(),
		2,
		"no process started again"
	);
	assert_eq!(state["turns"].as_array().unwrap().len(), 1, "the change ran a turn");
	assert_eq!(threads(&rig), [thread], "the process showed another object");
	assert!(bot.stop().success(), "the bot exited with a failure");
}

#[test]
fn a_setting_without_an_answer_is_never_sent_to_a_reopened_process() {
	let rig = hosting("bot-thread-set-unanswered");
	let bot = rig.serve(acp(), None);
	rig.room(1, "r1", "reply:one", true);
	rig.wait_for_cursor(1);
	let word = opened(&rig);
	let on = link(&rig, 1);
	let workdir = rig.workdir("r1");
	std::fs::write(workdir.join("lose-set-answer"), []).unwrap();

	act(&rig, 2, "bob", &on, "set", r#"{"id":"model","value":"large"}"#, &word);
	let unknown = "The agent did not confirm whether the setting changed.";
	eventually("the setting outcome or a duplicate send", || {
		(rig.log().contains(unknown) || read(workdir.join("set.log")).lines().count() > 1).then_some(())
	});
	assert_eq!(read(workdir.join("set.log")), "model \"large\"\n");
	assert_eq!(read(workdir.join("runs.log")).lines().count(), 1);
	assert!(rig.log().contains(unknown));
	assert!(bot.stop().success());
}

/// A conversation whose process the bound let go of waits for that process
/// to close before its next turn starts another, instead of failing on the
/// record the closing process still holds.
#[test]
fn a_message_to_an_evicted_conversation_waits_for_its_process_to_close() {
	let rig = Rig::new("bot-thread-evicted");
	let bot = rig.serve(acp(), None);
	for n in 1..=4 {
		rig.direct(n, &format!("c{n}"), "reply:one");
		rig.wait_for_replies(usize::try_from(n).unwrap());
		rig.wait_for_cursor(n);
	}
	std::fs::write(rig.workdir("c1").join("hold-close"), []).unwrap();
	rig.direct(5, "c5", "reply:five");
	rig.wait_for_replies(5);
	rig.direct(6, "c1", "reply:again");
	let sent = rig.wait_for_replies(6);
	assert_eq!(sent[5]["text"], "again", "{sent:?}");
	rig.wait_for_cursor(6);
	let log = rig.log();
	assert!(
		!log.contains("something went wrong") && !log.contains("harness group record"),
		"{log}"
	);
	assert!(bot.stop().success(), "the bot exited with a failure");
}
