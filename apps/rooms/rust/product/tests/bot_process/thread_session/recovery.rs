//! Recover the exact room view and settings after a delayed receipt or an idle reopen.
use super::*;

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
