//! A file the bot sends in a direct conversation stays readable after the
//! `send` verb's process has exited, because a reader opens it later. The
//! bot's session holds the bytes from then on.
use super::captp::{World, action};
use super::session_rig::{attach, host, run_within};
use serde_json::json;
use std::{path::Path, time::Duration};

/// The first attached file the session behind `link` shows, read to the end.
fn read_back(link: &str, destination: &Path) -> Result<Vec<u8>, String> {
	run_within(Duration::from_secs(25), async {
		let runtime = host().await;
		let view = attach(&runtime, link).await;
		let batch = view.events("", false).await.unwrap();
		let attachment = batch
			.events
			.iter()
			.find(|event| !event.attachments.is_empty())
			.map(|event| event.attachments[0].clone())
			.expect("the session shows the line with the file");
		let read = view.fetch(&attachment, destination, std::future::pending()).await;
		runtime.close(glowcap::PendingWork::Cancel).await.unwrap();
		read.map(|_| std::fs::read(destination).unwrap())
			.map_err(|error| error.to_string())
	})
}

#[test]
fn a_file_sent_in_a_direct_conversation_is_read_after_the_verb_exits() {
	let world = World::new("bot-direct-file");
	let bot = world.serve();
	world.dm("reply:ready");
	world.await_line("direct", "ready");
	let work = std::fs::read_dir(world.rig.dir.join("work"))
		.unwrap()
		.flatten()
		.next()
		.unwrap()
		.path();
	// More than one read of the source, so the copy is assembled in order.
	let content: Vec<u8> = (0..150_000usize).map(|at| (at % 251) as u8).collect();
	std::fs::write(work.join("picture.bin"), &content).unwrap();
	let send = action(
		"send",
		json!({"text": ["a picture"], "file": [work.join("picture.bin")]}),
		&[],
	);
	world.dm(&format!("act:{}", json!([send])));
	// The reply follows the verb's exit, so its process is gone by now.
	world.await_line("direct", "exit=0");
	// The friend's session holds the line as received. The bot's own session
	// holds it as sent.
	for (peer, name) in [(1, "received.bin"), (0, "sent.bin")] {
		let read = read_back(&world.fixture.peers[peer].link, &world.fixture.temp.join(name));
		assert_eq!(read, Ok(content.clone()), "{name}");
	}
	world.stopped(bot);
	world.finish();
}
