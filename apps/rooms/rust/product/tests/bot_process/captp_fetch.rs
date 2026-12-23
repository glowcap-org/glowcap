//! An agent saves a file from an earlier line that did not address the bot,
//! with the line and index its prompt shows.
use super::captp::{World, action, bytes};
use super::captp_direct::{output, output_file, replies};
use super::rig::eventually;
use super::session_rig::{attach, host, run_within};
use rooms_application::room::place::Place;
use rooms_services::session::attached::{EffectStatus, Outgoing};
use serde_json::{Value, json};
use std::time::Duration;

#[test]
fn a_turn_saves_a_file_from_a_line_that_did_not_address_the_bot() {
	let world = World::new("bot-fetch-earlier");
	let bot = world.serve();
	let content = bytes(150_000);
	let source = world.fixture.temp.join("plan.bin");
	std::fs::write(&source, &content).unwrap();
	let room = world.fixture.room_id(1);
	run_within(Duration::from_secs(60), async {
		let runtime = host().await;
		let friend = attach(&runtime, &world.fixture.peers[1].link).await;
		let files = [Outgoing::open(&source).unwrap()];
		let posted = friend
			.send_files("fetch-earlier-1", &room, Place::Main, "the plan", &files, 15_000)
			.await
			.unwrap();
		assert_eq!(posted.sent.status, EffectStatus::Committed);
		runtime.close(glowcap::PendingWork::Cancel).await.unwrap();
	});
	let line = eventually("the posted line", || {
		let posted = world.seen().into_iter().find(|line| line.text == "the plan")?;
		posted.line.map(|(id, _)| id.to_string())
	});
	let fetch = |line: &str| action("fetch", json!({"line": [line]}), &[]);
	// The saved copy goes with its turn, so the turn waits until it is read.
	let steps = json!([fetch(&line), fetch("no-such-line"), {"after": "seen"}]);
	world.room(&format!("@bot-host act:{steps}"));

	let refused = output(&world, 1);
	assert_eq!(refused["error"]["class"], "invalid", "{refused}");
	let message = refused["error"]["message"].as_str().unwrap();
	assert!(message.contains("Use a `line` and `index`"), "{message}");

	let saved = output(&world, 0);
	assert_eq!(saved["ok"], true, "{saved}");
	assert_eq!(
		(saved["name"].as_str(), saved["size"].as_u64()),
		(Some("plan.bin"), Some(150_000)),
		"{saved}"
	);
	let printed = output_file(&world, 0);
	let work = printed.parent().unwrap();
	let path = saved["saved"].as_str().unwrap();
	assert!(path.starts_with("inbox/"), "{path}");
	assert_eq!(std::fs::read(work.join(path)).unwrap(), content);

	let prompt = std::fs::read_to_string(work.join("prompt.txt")).unwrap();
	let shown = prompt
		.lines()
		.filter_map(|line| serde_json::from_str::<Value>(line).ok())
		.find(|shown| shown["text"] == "the plan")
		.unwrap();
	assert_eq!(shown["line"], line, "{shown}");
	assert_eq!(shown["files"][0]["name"], "plan.bin", "{shown}");

	std::fs::write(work.join("seen"), "").unwrap();
	assert_eq!(
		eventually("the turn's reply", || replies(&world).first().cloned()),
		"exit=0 exit=1 after"
	);
	world.stopped(bot);
	world.finish();
}
