//! A setting a member chose lasts as long as its saved agent session: the
//! session's next process takes it back after an idle close and after the
//! bot starts again, a choice made in a fresh session's first turn is kept
//! once the session is saved, and a shared session's choices end with it.
//! A value the agent no longer offers is told once by the next turn and
//! forgotten then. The scripted agent starts every process on the model
//! `small`, so each choice it takes back is a line in `set.log`.
use super::feed::{closed, entry_titles, hosted, hosting, progress, transcripts};
use super::rig::{Rig, eventually, logged_lines};
use super::thread_acts::act;
use super::thread_lines::{acp, link, opened};
use serde_json::{Value, json};
use std::path::Path;

const LARGE: &str = r#"{"id":"model","value":"large"}"#;

fn read(path: std::path::PathBuf) -> String {
	std::fs::read_to_string(path).unwrap_or_default()
}

/// Every process the scripted agent ran in `workdir` has closed its session.
fn all_closed(workdir: &Path) {
	eventually("every process to close its session", || {
		let runs = logged_lines(workdir, "runs.log").len();
		(runs > 0 && logged_lines(workdir, "closed.log").len() == runs).then_some(())
	});
}

fn set_lines(workdir: &Path) -> Vec<String> {
	logged_lines(workdir, "set.log")
}

/// Every line the bot's turns said about a value the agent could not take
/// back.
fn unrestored(rig: &Rig) -> Vec<String> {
	let titles = transcripts(rig).into_iter().flat_map(|n| entry_titles(&hosted(rig, n)));
	titles.filter(|title| title.contains("could not set")).collect()
}

/// Whether the bot keeps the choice of `large` with any saved session.
fn keeps_large(rig: &Rig) -> bool {
	read(rig.dir.join("sessions.json")).contains(r#""large""#)
}

/// The session the conversation's next turn resumed took the choice back.
fn turn_takes_it_back(rig: &Rig, at: u64, workdir: &Path, sets: usize) {
	rig.room(at, "r1", &format!("reply:turn {at}"), true);
	rig.wait_for_cursor(at);
	assert!(read(workdir.join("opened.txt")).starts_with("resume"));
	assert_eq!(set_lines(workdir), vec!["model \"large\""; sets]);
}

#[test]
fn a_choice_on_a_parked_session_outlasts_the_idle_close_and_a_bot_restart() {
	let rig = hosting("bot-chosen-parked");
	rig.idle_ms.set(Some(300));
	let bot = rig.serve(acp(), None);
	rig.room(1, "r1", "reply:one", true);
	rig.wait_for_cursor(1);
	let word = opened(&rig);
	let on = link(&rig, 1);
	let workdir = rig.workdir("r1");
	act(&rig, 2, "bob", &on, "set", LARGE, &word);
	eventually("the setting", || (set_lines(&workdir).len() == 1).then_some(()));
	all_closed(&workdir);
	turn_takes_it_back(&rig, 3, &workdir, 2);
	assert!(bot.stop().success());

	let bot = rig.serve(acp(), None);
	turn_takes_it_back(&rig, 4, &workdir, 3);
	assert!(bot.stop().success());
}

/// A choice made in a fresh session's first turn is kept with the session
/// that turn saves, past an idle close or a restart of the bot.
fn a_first_turn_choice_is_kept(label: &str, restart: bool) {
	let rig = hosting(label);
	rig.idle_ms.set(Some(300));
	let bot = rig.serve(acp(), None);
	rig.room(1, "r1", "wait-file:one", true);
	let workdir = rig.workdir("r1");
	eventually("the turn to start", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	let word = opened(&rig);
	let on = link(&rig, 1);
	act(&rig, 2, "bob", &on, "set", LARGE, &word);
	eventually("the setting", || (set_lines(&workdir).len() == 1).then_some(()));
	std::fs::write(workdir.join("release"), "").unwrap();
	rig.wait_for_cursor(2);
	let bot = if restart {
		eventually("the first turn to end", || {
			let first = *transcripts(&rig).first()?;
			(progress(&hosted(&rig, first)) == closed("done")).then_some(())
		});
		assert!(bot.stop().success());
		rig.serve(acp(), None)
	} else {
		all_closed(&workdir);
		bot
	};
	turn_takes_it_back(&rig, 3, &workdir, 2);
	assert!(bot.stop().success());
}

#[test]
fn a_choice_made_in_a_fresh_sessions_first_turn_is_kept() {
	a_first_turn_choice_is_kept("bot-chosen-first-turn", false);
}

#[test]
fn a_choice_made_in_a_fresh_sessions_first_turn_outlasts_a_bot_restart() {
	a_first_turn_choice_is_kept("bot-chosen-first-turn-restart", true);
}

/// A room whose session took the choice of `large` and closed idle, so the
/// next process resumes it. Returns the bot, the thread's word, its link, and
/// the session's working directory.
fn chose_large(label: &str) -> (Rig, super::rig::Bot, String, String, std::path::PathBuf) {
	let rig = hosting(label);
	rig.idle_ms.set(Some(300));
	let bot = rig.serve(acp(), None);
	rig.room(1, "r1", "reply:one", true);
	rig.wait_for_cursor(1);
	let word = opened(&rig);
	let on = link(&rig, 1);
	let workdir = rig.workdir("r1");
	act(&rig, 2, "bob", &on, "set", LARGE, &word);
	eventually("the choice to be kept", || keeps_large(&rig).then_some(()));
	all_closed(&workdir);
	(rig, bot, word, on, workdir)
}

#[test]
fn a_value_the_agent_no_longer_offers_is_told_once_then_forgotten() {
	let (rig, bot, _, _, workdir) = chose_large("bot-chosen-unoffered");
	std::fs::write(workdir.join("small-only"), []).unwrap();
	rig.room(3, "r1", "reply:turn 3", true);
	rig.wait_for_cursor(3);
	let told = ["The agent started again and could not set Model back to large.".to_owned()];
	eventually("the turn to say so", || (unrestored(&rig) == told).then_some(()));
	eventually("the told value to be forgotten", || (!keeps_large(&rig)).then_some(()));
	// The log hears what the bot let go of once the session map holds it.
	eventually("bot.log to name the setting and its value", || {
		rig.log()
			.contains(r#"no longer keeps model set to "large", as a member chose"#)
			.then_some(())
	});
	assert_eq!(set_lines(&workdir).len(), 1, "nothing goes out for a value not offered");
	all_closed(&workdir);
	rig.room(4, "r1", "reply:turn 4", true);
	rig.wait_for_cursor(4);
	assert_eq!(logged_lines(&workdir, "opens.log").len(), 3);
	assert_eq!(unrestored(&rig), told, "the next start is quiet");
	assert_eq!(set_lines(&workdir).len(), 1);
	assert!(bot.stop().success());
}

/// A setting change that starts a parked session again, whose process could
/// not set a remembered value back and idles out before any turn, leaves the
/// value remembered, and the next turn tells it.
#[test]
fn a_value_not_set_back_by_a_reopen_waits_for_a_turn_to_tell_it() {
	let (rig, bot, word, on, workdir) = chose_large("bot-chosen-reopen");
	std::fs::write(workdir.join("small-only"), []).unwrap();
	act(&rig, 3, "bob", &on, "set", LARGE, &word);
	eventually("the session to start again", || {
		(logged_lines(&workdir, "runs.log").len() == 2).then_some(())
	});
	all_closed(&workdir);
	assert!(keeps_large(&rig), "no turn told it, so it is still remembered");
	assert_eq!(unrestored(&rig), Vec::<String>::new());
	rig.room(4, "r1", "reply:turn 4", true);
	rig.wait_for_cursor(4);
	let told = ["The agent started again and could not set Model back to large.".to_owned()];
	eventually("the turn to say so", || (unrestored(&rig) == told).then_some(()));
	eventually("the told value to be forgotten", || (!keeps_large(&rig)).then_some(()));
	assert!(bot.stop().success());
}

/// A remembered value whose change stops the agent is sent once. The bot
/// forgets it and says why in `bot.log`, and the turn's next try resumes the
/// session without it, as every later start does.
#[test]
fn a_value_that_stops_the_agent_is_forgotten_and_not_sent_again() {
	let (rig, bot, _, _, workdir) = chose_large("bot-chosen-stops");
	std::fs::write(workdir.join("lose-set-answer"), []).unwrap();
	rig.room(3, "r1", "reply:turn 3", true);
	rig.wait_for_cursor(3);
	assert_eq!(set_lines(&workdir).len(), 2, "the change went out once");
	eventually("the value to be forgotten", || (!keeps_large(&rig)).then_some(()));
	let session = read(workdir.join("opens.log"));
	let session = session
		.lines()
		.next()
		.and_then(|line| line.split(' ').nth(1))
		.unwrap_or_default();
	let stopped = format!("session {session}: the agent stopped while taking back model set to \"large\"");
	eventually("bot.log to name the session, the setting, and the value", || {
		rig.log().contains(&stopped).then_some(())
	});
	rig.room(4, "r1", "reply:turn 4", true);
	rig.wait_for_cursor(4);
	assert!(read(workdir.join("opened.txt")).starts_with("resume"));
	assert_eq!(set_lines(&workdir).len(), 2, "no later start sends it");
	assert!(bot.stop().success());
}

#[test]
fn a_shared_sessions_choice_outlasts_its_process_and_ends_when_the_session_is_missing() {
	let rig = hosting("bot-chosen-shared");
	rig.idle_ms.set(Some(300));
	let mut flags = acp();
	flags["session-scope"] = json!(["bot"]);
	let bot = rig.serve(flags, None);
	rig.room(1, "r1", "reply:one", true);
	rig.wait_for_cursor(1);
	let word = opened(&rig);
	let on = link(&rig, 1);
	let workdir = rig.dir.join("agent-workspace");
	let saved = rig.dir.join("shared-session.json");
	act(&rig, 2, "bob", &on, "set", LARGE, &word);
	eventually("the setting to be kept with the shared session", || {
		let saved: Value = serde_json::from_str(&read(saved.clone())).ok()?;
		(saved["chosen"] == json!([{"id": "model", "value": "large"}])).then_some(())
	});
	all_closed(&workdir);
	turn_takes_it_back(&rig, 3, &workdir, 2);
	all_closed(&workdir);

	std::fs::write(workdir.join("refuse-resume"), []).unwrap();
	act(&rig, 4, "bob", &on, "set", LARGE, &word);
	eventually("the missing session to be cleared", || {
		(read(saved.clone()).trim() == "null").then_some(())
	});
	std::fs::remove_file(workdir.join("refuse-resume")).unwrap();
	rig.room(5, "r1", "reply:fresh", true);
	rig.wait_for_cursor(5);
	assert!(read(workdir.join("opened.txt")).starts_with("new"));
	assert_eq!(set_lines(&workdir).len(), 2, "the new session took back nothing");
	assert!(bot.stop().success());
}
