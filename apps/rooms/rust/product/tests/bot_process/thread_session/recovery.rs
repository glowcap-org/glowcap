//! Recover the exact room view and settings after a delayed receipt or an idle reopen.
use super::*;
use crate::feed::closed;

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
fn a_nested_room_turn_keeps_its_exact_session_when_the_reply_finishes_first() {
	let rig = hosting("bot-shared-thread-close-link");
	let mut flags = acp();
	flags["session-scope"] = json!(["bot"]);
	let bot = rig.serve(flags, None);
	rig.room(1, "r1", "reply:opening room thread", true);
	rig.wait_for_cursor(1);
	let shown = first_listed_turn(&rig);
	let word = opened(&rig);

	let held = rig.rooms.join("link-faults.hold");
	std::fs::write(&held, []).unwrap();
	std::fs::write(rig.rooms.join("link-faults"), "hold\n").unwrap();
	rig.push(json!({
		"at": 2, "conversation": "r1", "kind": "room", "sender": "ann",
		"text": "reply:nested room turn", "in": word,
	}));
	rig.wait_for_cursor(2);
	assert!(lines(&rig).iter().any(|line| line == "nested room turn"));
	let record = transcripts(&rig)[1];
	assert_ne!(progress(&hosted(&rig, record)), closed("done"));
	std::fs::remove_file(held).unwrap();

	let ended = eventually("the nested turn to preserve its session before closing", || {
		let transcript = hosted(&rig, record);
		(progress(&transcript) == closed("done")).then_some(transcript)
	});
	let linked = &ended["head"]["within"];
	assert_eq!(linked["kind"], "thread", "{ended}");
	let reference = linked["reference"].as_u64().unwrap();
	let exact_link = format!("under={record} number={reference} target={shown}");
	assert!(
		rig.calls()
			.iter()
			.any(|call| call["call"] == "link" && call["text"] == exact_link)
	);
	assert!(bot.stop().success());
}

/// A setting change that arrives while the idle process is still closing
/// waits for that process and starts the session again. The agent runs on
/// past the end of its input here, so the process stays closing until the
/// bot's grace ends it.
#[test]
fn a_change_during_an_idle_close_waits_and_starts_the_session_again() {
	let rig = hosting("bot-thread-set-closing");
	rig.idle_ms.set(Some(1500));
	let bot = rig.serve(acp(), None);
	rig.room(1, "r1", "reply:one", true);
	rig.wait_for_cursor(1);
	let word = opened(&rig);
	let on = link(&rig, 1);
	let workdir = rig.workdir("r1");
	std::fs::write(workdir.join("outlive-input"), []).unwrap();
	eventually("the idle process to be asked to close", || {
		(!read(workdir.join("closed.log")).is_empty()).then_some(())
	});
	act(&rig, 2, "bob", &on, "set", r#"{"id":"model","value":"large"}"#, &word);
	eventually("the setting", || {
		(read(workdir.join("set.log")) == "model \"large\"\n").then_some(())
	});
	std::fs::remove_file(workdir.join("outlive-input")).unwrap();
	let log = rig.log();
	assert!(!log.contains("did nothing"), "{log}");
	assert_eq!(logged_lines(&workdir, "runs.log").len(), 2, "one process started again");
	assert!(bot.stop().success(), "the bot exited with a failure");
}
