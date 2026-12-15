//! What `serve` refuses before it takes the lease or stores anything: an agent
//! that is not installed and an environment variable it cannot read.
use super::rig::{Rig, logged_lines};
use super::words;
use serde_json::json;

#[test]
fn serve_refuses_an_agent_that_is_not_installed_before_storing_anything() {
	let rig = Rig::new("bot-no-agent");
	let empty = rig.dir.with_file_name("empty-path");
	std::fs::create_dir(&empty).unwrap();
	let (refused, ok) = rig.run_env(
		"serve",
		json!({"rooms-dir": [rig.rooms], "harness": ["claude"], "glowcap": [rig.glowcap()]}),
		&[("PATH", empty.to_str().unwrap())],
	);
	assert!(!ok && refused["error"]["class"] == "config", "{refused}");
	// The same shape `session access` prints, retry advice included.
	assert_eq!(refused["error"]["retry"], "after-request-change", "{refused}");
	let message = refused["error"]["message"].as_str().unwrap();
	assert!(message.contains("--harness claude runs claude-agent-acp"), "{message}");
	assert!(
		!rig.dir.join("config.json").exists(),
		"a refused serve stored its settings"
	);
}

#[test]
fn an_unknown_variable_is_refused_by_name_before_anything_starts() {
	let rig = Rig::new("bot-unknown-variable");
	let (said, ok) = rig.run_env("serve", json!({}), &[("GLOWCAP_ROOMS_BOT_UNKNOWN", "value")]);
	assert!(!ok, "{said}");
	let message = said["error"]["message"].as_str().unwrap();
	assert!(message.starts_with("GLOWCAP_ROOMS_BOT_UNKNOWN is set"), "{said}");
	assert!(!rig.dir.join("lock").exists(), "the refused serve took the lease");
}

#[test]
fn a_damaged_shared_slot_leaves_conversation_scope_and_its_history_usable() {
	let rig = Rig::new("bot-shared-slot-damaged");
	let bot = rig.serve(json!({}), None);
	rig.direct(1, "c1", "reply:original conversation");
	assert_eq!(rig.wait_for_replies(1)[0]["text"], "original conversation");
	rig.wait_for_cursor(1);
	assert!(bot.stop().success());
	let workdir = rig.workdir("c1");
	let opened = logged_lines(&workdir, "opens.log");
	let session = opened[0].strip_prefix("new ").unwrap();

	let shared = rig.dir.join("shared-session.json");
	let damaged = b"{";
	std::fs::write(&shared, damaged).unwrap();
	let (refused, ok) = rig.run("serve", json!({"rooms-dir": [rig.rooms], "session-scope": ["bot"]}));
	assert!(!ok, "{refused}");
	let message = refused["error"]["message"].as_str().unwrap();
	assert!(
		message.contains("move shared-session.json aside as a backup"),
		"{message}"
	);

	let bot = rig.serve(json!({"session-scope": ["conversation"]}), None);
	rig.direct(2, "c1", "reply:resumed conversation");
	assert_eq!(rig.wait_for_replies(2)[1]["text"], "resumed conversation");
	rig.wait_for_cursor(2);
	assert!(bot.stop().success());
	assert_eq!(logged_lines(&workdir, "opens.log")[1], format!("resume {session}"));
	assert_eq!(std::fs::read(&shared).unwrap(), damaged);

	std::fs::rename(&shared, rig.dir.join("shared-session.backup")).unwrap();
	let bot = rig.serve(json!({"session-scope": ["bot"]}), None);
	rig.direct(3, "c1", "reply:fresh shared session");
	assert_eq!(rig.wait_for_replies(3)[2]["text"], "fresh shared session");
	rig.wait_for_cursor(3);
	assert!(bot.stop().success());
	assert!(shared.is_file());
}

/// A write that fails once as the first start stores what the session's first
/// answer vouched for is tried again with backoff, instead of ending the bot.
#[test]
fn a_failed_write_of_the_settings_and_link_is_tried_again_and_the_bot_serves() {
	let rig = Rig::new("bot-link-write-retry");
	let bot = rig.serve(json!({}), Some("link-write"));
	// The serving line comes from the retry's own save, and the log line that
	// says it worked follows it.
	super::rig::eventually("the retry to be logged", || {
		rig.log().contains(words::SAVED_ON_RETRY).then_some(())
	});
	let log = rig.log();
	assert!(
		log.contains(&format!("saving the settings and link {}", words::TRYING_AGAIN)),
		"{log}"
	);
	assert!(rig.dir.join("config.json").exists(), "the retry stored no settings");
	assert!(bot.stop().success(), "the bot ended with a failure");
}
