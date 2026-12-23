//! An agent saves a file from an earlier line of its conversation, with the
//! line and index a prompt showed.
use super::captp::{World, action, bytes};
use super::captp_direct::{output, output_file, replies};
use super::rig::eventually;
use super::session_rig::{attach, host, run_within};
use rooms_application::room::place::Place;
use rooms_services::session::attached::{EffectStatus, Outgoing};
use serde_json::{Value, json};
use std::{
	path::Path,
	time::{Duration, Instant},
};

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
	let path = Path::new(saved["saved"].as_str().unwrap());
	assert!(path.starts_with(work.join("inbox")), "{saved}");
	assert_eq!(std::fs::read(path).unwrap(), content);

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

/// `ready` once it gives a value. It lets the runtime of the test poll its
/// session between looks, so the file's sender goes on serving its bytes.
async fn soon<T>(what: &str, mut ready: impl FnMut() -> Option<T>) -> T {
	let until = Instant::now() + Duration::from_secs(45);
	loop {
		if let Some(value) = ready() {
			return value;
		}
		assert!(Instant::now() < until, "timed out waiting for {what}");
		tokio::time::sleep(Duration::from_millis(50)).await;
	}
}

/// A private message always addresses the bot. The copy saved for its turn
/// goes with that turn, and a later turn saves the file again by its line.
#[test]
fn a_later_turn_saves_a_file_a_private_message_sent_to_an_earlier_one() {
	let world = World::new("bot-fetch-addressed");
	let bot = world.serve();
	world.dm("reply:ready");
	world.await_line("direct", "ready");
	let direct = world.direct();
	let content = bytes(150_000);
	let source = world.fixture.temp.join("plan.bin");
	std::fs::write(&source, &content).unwrap();
	run_within(Duration::from_secs(120), async {
		let runtime = host().await;
		let friend = attach(&runtime, &world.fixture.peers[1].link).await;
		let files = [Outgoing::open(&source).unwrap()];
		let posted = friend
			.send_files(
				"fetch-addressed-1",
				&direct,
				Place::Main,
				"describe-files",
				&files,
				15_000,
			)
			.await
			.unwrap();
		assert_eq!(posted.sent.status, EffectStatus::Committed);
		let first = soon("the first turn's reply", || {
			let mut seen = world.seen().into_iter();
			let reply = seen.find(|line| line.kind == "direct" && line.text.starts_with("inbox/"))?;
			reply.text.split(' ').next().map(str::to_owned)
		})
		.await;
		let posted = world.seen().into_iter().find(|line| line.text == "describe-files");
		let line = posted.and_then(|posted| posted.line).unwrap().0.to_string();
		let steps = json!([action("fetch", json!({"line": [line]}), &[]), {"after": "seen"}]);
		world.dm(&format!("act:{steps}"));

		let work = world.rig.dir.join("work");
		let saved = soon("the later turn's output", || {
			let mut conversations = std::fs::read_dir(&work).ok()?.flatten();
			conversations.find_map(|conversation| std::fs::read(conversation.path().join("act-0.out")).ok())
		})
		.await;
		let saved: Value = serde_json::from_slice(&saved).unwrap();
		assert_eq!(saved["ok"], true, "{saved}");
		let path = Path::new(saved["saved"].as_str().unwrap());
		assert!(!path.ends_with(&first), "{first} is the earlier turn's copy");
		assert_eq!(std::fs::read(path).unwrap(), content);
		let own = path.ancestors().nth(3).unwrap();
		assert!(!own.join(&first).exists(), "the earlier turn's copy stayed");
		std::fs::write(own.join("seen"), "").unwrap();
		runtime.close(glowcap::PendingWork::Cancel).await.unwrap();
	});
	world.await_line("direct", "exit=0 after");
	world.stopped(bot);
	world.finish();
}

/// What its asker says while a turn works joins that turn, and a file on it
/// can be fetched by its line before the turn ends. The test runs the command
/// as the harness's shell would.
#[test]
fn a_turn_saves_a_file_from_a_line_that_joined_it() {
	let world = World::new("bot-fetch-joined");
	let bot = world
		.rig
		.serve_linked(&world.fixture.peers[0].link, super::thread_lines::acp());
	world.room("@bot-host wait-file:read it");
	let work = eventually("the turn to start", || {
		let mut conversations = std::fs::read_dir(world.rig.dir.join("work")).ok()?.flatten();
		conversations.find_map(|own| own.path().join("waiting.marker").exists().then(|| own.path()))
	});
	let room = world.fixture.room_id(0);
	let content = bytes(150_000);
	let source = world.fixture.temp.join("plan.bin");
	std::fs::write(&source, &content).unwrap();
	let turn = std::fs::read_dir(world.rig.dir.join("turns"))
		.unwrap()
		.flatten()
		.next()
		.unwrap()
		.path();
	let (link, target) = (world.fixture.peers[1].link.clone(), world.fixture.room_id(1));
	let (done, ended) = std::sync::mpsc::channel::<()>();
	// The sender serves the bytes, so its session runs until the command ends.
	let sender = std::thread::spawn(move || {
		run_within(Duration::from_secs(120), async {
			let runtime = host().await;
			let friend = attach(&runtime, &link).await;
			let files = [Outgoing::open(&source).unwrap()];
			let posted = friend
				.send_files(
					"fetch-joined-1",
					&target,
					Place::Main,
					"@bot-host see this",
					&files,
					15_000,
				)
				.await
				.unwrap();
			assert_eq!(posted.sent.status, EffectStatus::Committed);
			soon("the command to end", || {
				(ended.try_recv() != Err(std::sync::mpsc::TryRecvError::Empty)).then_some(())
			})
			.await;
			runtime.close(glowcap::PendingWork::Cancel).await.unwrap();
		});
	});
	let steered = eventually("the line to join the turn", || {
		let text = std::fs::read_to_string(work.join("steered.txt")).ok()?;
		text.contains("see this").then_some(text)
	});
	let (_, said) = steered.split_once('{').unwrap();
	let said: Value = serde_json::from_str(&format!("{{{said}")).unwrap();
	let named = json!({"line": [said["line"]]});
	let (saved, ok) = world.rig.run_turn_at(&turn, &room, "fetch", named, &[]);
	drop(done);
	sender.join().unwrap();
	assert!(ok, "{saved}");
	let path = Path::new(saved["saved"].as_str().unwrap());
	assert!(path.starts_with(work.join("inbox")), "{saved}");
	assert_eq!(std::fs::read(path).unwrap(), content);
	std::fs::write(work.join("release"), "").unwrap();
	world.await_line("room", "read it");
	world.stopped(bot);
	world.finish();
}
