//! The agent session a conversation's thread object shows outlives each of
//! its processes: a process the bot closes on its idle bound leaves the
//! object open, the next turn's process reports into it, and it ends only
//! when the bot stops. The object names the room thread word it answers in,
//! and a resumed session reports its settings as a new one does.
use super::feed::{hosted, hosting, lines, progress, transcripts};
use super::rig::{Rig, eventually, logged_lines};
use super::thread_acts::act;
use super::thread_lines::{acp, link, opened};
use serde_json::{Value, json};

#[path = "thread_session/view_budget.rs"]
mod view_budget;

fn read(path: std::path::PathBuf) -> String {
	std::fs::read_to_string(path).unwrap_or_default()
}

/// The objects the session hosted as threads, in the order hosted.
fn threads(rig: &Rig) -> Vec<u64> {
	rig.calls()
		.iter()
		.filter(|call| call["call"] == "open" && call["text"] == "thread")
		.filter_map(|call| call["base"].as_u64())
		.collect()
}

fn withdrawn(rig: &Rig, n: u64) -> bool {
	rig.calls()
		.iter()
		.any(|call| call["call"] == "withdraw" && call["base"] == n)
}

fn first_listed_turn(rig: &Rig) -> u64 {
	eventually("the first session to list its turn", || {
		let thread = *threads(rig).first()?;
		if !rig.rooms.join(format!("hosted-{thread}.json")).is_file() {
			return None;
		}
		(hosted(rig, thread)["turns"].as_array()?.len() == 1).then_some(thread)
	})
}

#[test]
fn the_same_provider_thread_has_separate_rooms_turn_lists() {
	let rig = hosting("bot-shared-thread-views");
	let mut flags = acp();
	flags["session-scope"] = json!(["bot"]);
	let bot = rig.serve(flags, None);
	rig.room(1, "r1", "reply:room one", true);
	rig.wait_for_cursor(1);
	let room = first_listed_turn(&rig);
	rig.direct(2, "c1", "reply:private");
	rig.wait_for_cursor(2);
	rig.room(3, "r1", "reply:room two", true);
	rig.wait_for_cursor(3);
	assert_eq!(logged_lines(&rig.dir.join("agent-workspace"), "runs.log").len(), 1);
	let room_state = eventually("the room to list its second turn", || {
		let shown = hosted(&rig, room);
		(shown["turns"].as_array()?.len() == 2).then_some(shown)
	});
	let dm = eventually("the DM to list its turn", || {
		let dm = threads(&rig).into_iter().find(|thread| *thread != room)?;
		if !rig.rooms.join(format!("hosted-{dm}.json")).is_file() {
			return None;
		}
		let shown = hosted(&rig, dm);
		(shown["turns"].as_array()?.len() == 1).then_some(shown)
	});
	assert_eq!(threads(&rig).len(), 2);
	assert_eq!(room_state["turns"].as_array().unwrap().len(), 2, "{room_state}");
	assert_eq!(dm["turns"].as_array().unwrap().len(), 1, "{dm}");
	assert_eq!(room_state["word"], opened(&rig));
	assert_eq!(dm["word"], Value::Null);
	assert!(bot.stop().success());
}

#[test]
fn a_confirmed_shared_session_loss_retires_every_places_session_view() {
	let rig = hosting("bot-shared-thread-lost");
	rig.idle_ms.set(Some(300));
	let mut flags = acp();
	flags["session-scope"] = json!(["bot"]);
	let bot = rig.serve(flags, None);
	rig.room(1, "r1", "reply:room one", true);
	rig.wait_for_cursor(1);
	let room = first_listed_turn(&rig);
	let first_turn = transcripts(&rig)[0];
	rig.direct(2, "c1", "reply:private one");
	rig.wait_for_cursor(2);
	let dm = eventually("the DM's separate session view", || threads(&rig).get(1).copied());
	let workdir = rig.dir.join("agent-workspace");
	std::fs::write(workdir.join("refuse-resume"), []).unwrap();
	eventually("the DM's worker to close before the next prompt", || {
		let opened = logged_lines(&workdir, "opens.log").len();
		(opened > 0 && logged_lines(&workdir, "closed.log").len() == opened).then_some(())
	});

	rig.direct(3, "c1", "reply:cannot resume the saved session");
	rig.wait_for_cursor(3);
	assert!(lines(&rig).iter().any(|line| line.contains("lost its session history")));
	eventually("both views to record the lost session history", || {
		(hosted(&rig, room)["status"] == "reset" && hosted(&rig, dm)["status"] == "reset").then_some(())
	});
	assert!(!withdrawn(&rig, room) && !withdrawn(&rig, dm));
	assert_eq!(progress(&hosted(&rig, first_turn)), super::feed::closed("done"));
	assert!(lines(&rig).iter().any(|line| line == "room one"));

	rig.room(4, "r1", "reply:room two", true);
	rig.wait_for_cursor(4);
	let replacement = eventually("a new room session view", || threads(&rig).get(2).copied());
	assert_ne!(replacement, room);
	assert!(read(workdir.join("opened.txt")).starts_with("new"));
	assert!(lines(&rig).iter().any(|line| line == "room two"));
	assert!(bot.stop().success());
}

#[test]
fn a_shared_agents_room_session_lists_its_queued_turn_before_the_provider_is_available() {
	let rig = hosting("bot-shared-thread-queue");
	let mut flags = acp();
	flags["session-scope"] = json!(["bot"]);
	let bot = rig.serve(flags, None);
	rig.room(1, "r1", "reply:first room turn", true);
	rig.wait_for_cursor(1);
	let room = first_listed_turn(&rig);

	let workdir = rig.dir.join("agent-workspace");
	rig.direct(2, "c1", "wait-file:private reply");
	eventually("the private turn to hold the shared agent", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	let dm = eventually("the private session to list its first turn", || {
		let thread = *threads(&rig).get(1)?;
		if !rig.rooms.join(format!("hosted-{thread}.json")).is_file() {
			return None;
		}
		(hosted(&rig, thread)["turns"].as_array()?.len() == 1).then_some(thread)
	});
	rig.room(3, "r1", "reply:queued room turn", true);
	let queued = eventually("the room's newest session turn to show the waiting transcript", || {
		let transcript = *transcripts(&rig).get(2)?;
		let state = hosted(&rig, room);
		let turns = state["turns"].as_array()?;
		let [_, newest] = turns.as_slice() else {
			return None;
		};
		let reference = newest["transcript"]["reference"].as_u64()?;
		let expected_link = format!("under={room} number={reference} target={transcript}");
		let linked = rig
			.calls()
			.iter()
			.any(|call| call["call"] == "link" && call["text"] == expected_link);
		(linked && progress(&hosted(&rig, transcript)) == "waiting").then(|| newest.clone())
	});
	assert_eq!(hosted(&rig, dm)["turns"].as_array().unwrap().len(), 1);
	std::fs::write(workdir.join("release"), []).unwrap();
	rig.wait_for_cursor(3);
	let room = hosted(&rig, room);
	assert_eq!(room["turns"].as_array().unwrap().len(), 2, "{room}");
	assert_eq!(room["turns"][1], queued);
	assert!(bot.stop().success());
}

#[test]
fn a_late_agent_line_lists_its_exact_turn_and_settings_link() {
	let rig = hosting("bot-shared-thread-late-agent-line");
	let mut flags = acp();
	flags["session-scope"] = json!(["bot"]);
	flags["deadline"] = json!(["8"]);
	let bot = rig.serve(flags, None);
	let faults = rig.rooms.join("send-faults");
	std::fs::write(&faults, "pending\n".repeat(32)).unwrap();

	rig.room(1, "r1", "wait-file:reply after the agent line settles", true);
	let workdir = rig.dir.join("agent-workspace");
	eventually("the provider to start while its agent line is pending", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	let exact_link = link(&rig, 1);
	std::fs::write(&faults, "").unwrap();
	std::fs::write(workdir.join("release"), "").unwrap();
	rig.wait_for_cursor(1);

	let shown = first_listed_turn(&rig);
	let thread = hosted(&rig, shown);
	assert_eq!(thread["turns"][0]["act_link"], exact_link, "{thread}");
	assert!(thread["turns"][0]["line"].is_object(), "{thread}");
	assert!(
		lines(&rig)
			.iter()
			.any(|line| line == "reply after the agent line settles")
	);
	assert!(bot.stop().success());
}

#[test]
fn a_first_shared_turn_runs_while_its_session_open_stalls() {
	let rig = hosting("bot-shared-thread-first-stalled-open");
	let mut flags = acp();
	flags["session-scope"] = json!(["bot"]);
	flags["deadline"] = json!(["4"]);
	let bot = rig.serve(flags, None);
	std::fs::write(rig.rooms.join("thread-open-faults"), "stall\n").unwrap();
	rig.room(1, "r1", "reply:first shared reply without a session card", true);
	eventually("the first session open to begin", || threads(&rig).first().copied());
	rig.wait_for_cursor(1);
	assert!(
		lines(&rig)
			.iter()
			.any(|line| line == "first shared reply without a session card"),
		"a stalled Rooms open must not hold the first provider prompt"
	);
	assert!(bot.stop().success());
}

#[test]
fn a_first_shared_turn_runs_while_its_session_link_stalls() {
	let rig = hosting("bot-shared-thread-first-stalled-link");
	let mut flags = acp();
	flags["session-scope"] = json!(["bot"]);
	// The turn's deadline is shorter than the stalled link's host timeout.
	flags["deadline"] = json!(["4"]);
	let bot = rig.serve(flags, None);
	std::fs::write(rig.rooms.join("thread-link-faults"), "stall\n").unwrap();
	rig.room(1, "r1", "reply:first shared turn", true);
	eventually("the first session link to begin", || {
		let room = *threads(&rig).first()?;
		rig.calls()
			.iter()
			.any(|call| call["call"] == "link" && call["base"] == room)
			.then_some(())
	});
	rig.wait_for_cursor(1);
	assert!(lines(&rig).iter().any(|line| line == "first shared turn"));
	assert!(bot.stop().success());
}

#[test]
fn a_shared_turn_runs_when_its_rooms_session_cannot_add_the_queued_card() {
	let rig = hosting("bot-shared-thread-queue-stalled-link");
	let mut flags = acp();
	flags["session-scope"] = json!(["bot"]);
	flags["deadline"] = json!(["4"]);
	let bot = rig.serve(flags, None);
	rig.room(1, "r1", "reply:first room turn", true);
	rig.wait_for_cursor(1);
	let room = first_listed_turn(&rig);
	let room_links = || {
		rig.calls()
			.iter()
			.filter(|call| call["call"] == "link" && call["base"] == room)
			.count()
	};
	assert_eq!(room_links(), 1);

	let workdir = rig.dir.join("agent-workspace");
	rig.direct(2, "c1", "wait-file:private reply");
	eventually("the private turn to hold the shared agent", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	eventually("the private turn to finish linking its own session", || {
		let thread = *threads(&rig).get(1)?;
		if !rig.rooms.join(format!("hosted-{thread}.json")).is_file() {
			return None;
		}
		(hosted(&rig, thread)["turns"].as_array()?.len() == 1).then_some(())
	});
	// The hosting deadline is longer than this turn's reply deadline.
	std::fs::write(rig.rooms.join("thread-link-faults"), "stall\n").unwrap();
	rig.room(3, "r1", "reply:queued room turn", true);
	eventually("the room session to begin adding its waiting card", || {
		(room_links() == 2).then_some(())
	});
	std::fs::write(workdir.join("release"), []).unwrap();
	rig.wait_for_cursor(3);
	assert!(lines(&rig).iter().any(|line| line == "queued room turn"));
	assert_eq!(room_links(), 2, "the provider start must not repeat the stalled link");
	assert!(bot.stop().success());
}

#[test]
fn a_shared_agent_takes_a_rooms_setting_change_while_working_in_a_dm() {
	let rig = hosting("bot-shared-active-setting");
	let mut flags = acp();
	flags["session-scope"] = json!(["bot"]);
	let bot = rig.serve(flags, None);
	rig.room(1, "r1", "reply:room one", true);
	rig.wait_for_cursor(1);
	let word = opened(&rig);
	let on = link(&rig, 1);
	rig.direct(2, "c1", "wait-file:private reply");
	let workdir = rig.dir.join("agent-workspace");
	eventually("the DM turn to start", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	act(&rig, 3, "bob", &on, "set", r#"{"id":"model","value":"large"}"#, &word);
	eventually(
		"both conversations to report the setting while the DM still waits",
		|| {
			let [room, dm] = threads(&rig).try_into().ok()?;
			let choice = |number| {
				serde_json::from_str::<Value>(&read(rig.rooms.join(format!("hosted-{number}.json"))))
					.is_ok_and(|state| state["settings"][0]["value"]["choice"]["current"] == "large")
			};
			(choice(room) && choice(dm)).then_some(())
		},
	);
	for number in threads(&rig) {
		assert_eq!(hosted(&rig, number)["shared_settings"], true);
	}
	assert_eq!(read(workdir.join("set.log")), "model \"large\"\n");
	assert_eq!(logged_lines(&workdir, "runs.log").len(), 1);
	std::fs::write(workdir.join("release"), "").unwrap();
	rig.wait_for_cursor(3);
	assert!(bot.stop().success());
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
	assert_eq!(logged_lines(&workdir, "runs.log").len(), 2, "no process started again");
	assert_eq!(threads(&rig), [thread], "the next process showed another object");
	let state = hosted(&rig, thread);
	assert_eq!(state["status"], "open");
	assert_eq!(state["turns"].as_array().unwrap().len(), 2, "{state}");
	assert!(bot.stop().success(), "the bot exited with a failure");
	let ends = rig
		.calls()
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
	assert_eq!(logged_lines(&workdir, "runs.log").len(), 2, "no process started again");
	assert_eq!(state["turns"].as_array().unwrap().len(), 1, "the change ran a turn");
	assert_eq!(threads(&rig), [thread], "the process showed another object");
	assert!(bot.stop().success(), "the bot exited with a failure");
}

#[test]
fn a_shared_setting_reopens_with_no_optional_reports() {
	let rig = hosting("bot-shared-settings-quiet-resume");
	rig.idle_ms.set(Some(300));
	rig.reopen_ms.set(Some(1000));
	let mut flags = acp();
	flags["session-scope"] = json!(["bot"]);
	let bot = rig.serve(flags, None);
	rig.room(1, "r1", "reply:room one", true);
	rig.wait_for_cursor(1);
	let room = first_listed_turn(&rig);
	let word = opened(&rig);
	let on = link(&rig, 1);
	let workdir = rig.dir.join("agent-workspace");
	let group = rig.dir.join("groups/~agent");
	eventually("the shared worker to finish closing", || {
		(!group.exists()).then_some(())
	});

	std::fs::write(workdir.join("quiet-resume"), []).unwrap();
	act(&rig, 2, "bob", &on, "set", r#"{"id":"model","value":"large"}"#, &word);
	eventually("the setting to change on the resumed session", || {
		(hosted(&rig, room)["settings"][0]["value"]["choice"]["current"] == "large").then_some(())
	});
	assert_eq!(read(workdir.join("set.log")), "model \"large\"\n");
	assert_eq!(hosted(&rig, room)["turns"].as_array().unwrap().len(), 1);
	assert_eq!(threads(&rig), [room]);
	assert!(bot.stop().success());
}

#[test]
fn a_shared_settings_reopen_clears_only_a_confirmed_missing_session() {
	let rig = hosting("bot-shared-settings-missing");
	rig.idle_ms.set(Some(300));
	let mut flags = acp();
	flags["session-scope"] = json!(["bot"]);
	let bot = rig.serve(flags, None);
	rig.room(1, "r1", "reply:room one", true);
	rig.wait_for_cursor(1);
	let room = first_listed_turn(&rig);
	let word = opened(&rig);
	let on = link(&rig, 1);

	rig.direct(2, "c1", "reply:private one");
	rig.wait_for_cursor(2);
	let dm = eventually("the DM's separate view", || threads(&rig).get(1).copied());
	let workdir = rig.dir.join("agent-workspace");
	let group = rig.dir.join("groups/~agent");
	eventually("the shared worker to finish closing", || {
		(!group.exists()).then_some(())
	});
	let saved = rig.dir.join("shared-session.json");
	assert!(serde_json::from_str::<Value>(&read(saved.clone())).unwrap().is_object());

	let refusal = workdir.join("refuse-resume");
	std::fs::write(&refusal, "-32603").unwrap();
	act(&rig, 3, "bob", &on, "set", r#"{"id":"model","value":"large"}"#, &word);
	eventually("the ambiguous reopen failure", || {
		rig.log().contains("The agent could not start again").then_some(())
	});
	assert!(serde_json::from_str::<Value>(&read(saved.clone())).unwrap().is_object());
	assert!(!withdrawn(&rig, room) && !withdrawn(&rig, dm));
	assert_eq!(hosted(&rig, room)["status"], "open");
	assert_eq!(hosted(&rig, dm)["status"], "open");
	eventually("the failed worker to finish closing", || {
		(!group.exists()).then_some(())
	});

	std::fs::write(&refusal, []).unwrap();
	act(&rig, 4, "bob", &on, "set", r#"{"id":"model","value":"large"}"#, &word);
	eventually(
		"the confirmed missing session and both views to record the loss",
		|| {
			(rig.log().contains("The shared agent lost its session history")
				&& hosted(&rig, room)["status"] == "reset"
				&& hosted(&rig, dm)["status"] == "reset")
				.then_some(())
		},
	);
	assert!(!withdrawn(&rig, room) && !withdrawn(&rig, dm));
	assert_eq!(hosted(&rig, room)["turns"].as_array().unwrap().len(), 1);
	assert_eq!(hosted(&rig, dm)["turns"].as_array().unwrap().len(), 1);
	assert_eq!(read(saved).trim(), "null");
	assert!(read(workdir.join("set.log")).is_empty());

	rig.room(5, "r1", "reply:room two", true);
	rig.wait_for_cursor(5);
	assert!(read(workdir.join("opened.txt")).starts_with("new"));
	assert!(lines(&rig).iter().any(|line| line == "room two"));
	let replacement = link(&rig, 3);
	eventually("the replacement to list its turn", || {
		let current = *threads(&rig).get(2)?;
		if !rig.rooms.join(format!("hosted-{current}.json")).is_file() {
			return None;
		}
		(hosted(&rig, current)["turns"][0]["act_link"] == replacement).then_some(())
	});
	act(&rig, 6, "bob", &on, "set", r#"{"id":"model","value":"small"}"#, &word);
	eventually("the old view's setting act to be refused", || {
		rig.log()
			.contains("it names a session view that is no longer current")
			.then_some(())
	});
	assert!(read(workdir.join("set.log")).is_empty());
	act(
		&rig,
		7,
		"bob",
		&replacement,
		"set",
		r#"{"id":"model","value":"large"}"#,
		&word,
	);
	eventually("the current view's setting act to reach the agent", || {
		(read(workdir.join("set.log")) == "model \"large\"\n").then_some(())
	});
	assert!(bot.stop().success());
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
		(rig.log().contains(unknown) || logged_lines(&workdir, "set.log").len() > 1).then_some(())
	});
	assert_eq!(read(workdir.join("set.log")), "model \"large\"\n");
	assert_eq!(logged_lines(&workdir, "runs.log").len(), 1);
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

/// Whether `workdir`'s process log shows `count` starts.
fn started(workdir: &std::path::Path, count: usize) -> Option<()> {
	(logged_lines(workdir, "runs.log").len() == count).then_some(())
}

/// A room thread whose idle process closed, with a session that reopens on
/// a setting change and whose next close is answered only by the bot's grace.
fn parked_and_closed(rig: &Rig) -> (String, String, std::path::PathBuf) {
	rig.room(1, "r1", "reply:one", true);
	rig.wait_for_cursor(1);
	let word = opened(rig);
	let on = link(rig, 1);
	let workdir = rig.workdir("r1");
	eventually("the idle process to close its session", || {
		(!read(workdir.join("closed.log")).is_empty()).then_some(())
	});
	std::fs::write(workdir.join("hold-close"), []).unwrap();
	(word, on, workdir)
}

/// The turn after a reopen gave up on its process answers on a process of
/// its own, started once the one let go of is gone.
fn the_next_turn_waits_for_the_process_let_go(rig: &Rig, workdir: &std::path::Path, bot: super::rig::Bot) {
	rig.room(3, "r1", "reply:two", true);
	let log = eventually("the turn to end", || {
		let log = rig.log();
		log.contains("turn 1 finished").then_some(log)
	});
	assert!(
		log.contains("turn 1 finished in conversation r1") && log.contains(": answered\n"),
		"{log}"
	);
	assert!(
		!log.contains("something went wrong") && !log.contains("harness group record"),
		"{log}"
	);
	assert_eq!(logged_lines(workdir, "runs.log").len(), 3);
	assert!(bot.stop().success(), "the bot exited with a failure");
}

/// A setting change whose reopened session never opens lets its process go,
/// so a turn for the conversation waits until that process is gone instead
/// of starting a second one on the record it still holds.
#[test]
fn a_turn_waits_for_a_reopened_process_whose_session_never_opened() {
	let rig = hosting("bot-thread-reopen-unopened");
	rig.idle_ms.set(Some(300));
	rig.reopen_ms.set(Some(1000));
	let bot = rig.serve(acp(), None);
	let (word, on, workdir) = parked_and_closed(&rig);
	std::fs::write(workdir.join("hold-resume"), []).unwrap();
	act(&rig, 2, "bob", &on, "set", r#"{"id":"model","value":"large"}"#, &word);
	eventually("the reopened session to wait for its resume", || {
		workdir.join("resume-held").exists().then_some(())
	});
	std::fs::remove_file(workdir.join("hold-resume")).unwrap();
	the_next_turn_waits_for_the_process_let_go(&rig, &workdir, bot);
}

/// A reopen whose wait ends after its process started lets that process go
/// in the same way.
#[test]
fn a_turn_waits_for_a_process_a_timed_out_reopen_started() {
	let rig = hosting("bot-thread-reopen-slow");
	rig.idle_ms.set(Some(300));
	rig.reopen_ms.set(Some(500));
	let bot = rig.serve(acp(), Some("slow-reopen"));
	let (word, on, workdir) = parked_and_closed(&rig);
	act(&rig, 2, "bob", &on, "set", r#"{"id":"model","value":"large"}"#, &word);
	eventually("the reopened process to start", || started(&workdir, 2));
	the_next_turn_waits_for_the_process_let_go(&rig, &workdir, bot);
}
