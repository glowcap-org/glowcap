//! A file the bot sends in a direct conversation stays readable after the
//! `send` verb's process has exited, because a reader opens it later. The
//! bot's session holds the bytes from the moment the line is sent. A file the
//! session cannot copy sends nothing, and the verb fails.
use super::captp::{World, action};
use super::session_rig::{attach, host, run_within};
use serde_json::json;
use std::{path::Path, time::Duration};

/// The attached file at `place` in the line the session behind `link` shows,
/// read to the end.
fn read_back(link: &str, place: usize, destination: &Path) -> Result<Vec<u8>, String> {
	run_within(Duration::from_secs(25), async {
		let runtime = host().await;
		let view = attach(&runtime, link).await;
		let batch = view.events("", false).await.unwrap();
		let attachment = batch
			.events
			.iter()
			.find(|event| !event.attachments.is_empty())
			.map(|event| event.attachments[place].clone())
			.expect("the session shows the line with the file");
		let read = view.fetch(&attachment, destination, std::future::pending()).await;
		runtime.close(glowcap::PendingWork::Cancel).await.unwrap();
		read.map(|_| std::fs::read(destination).unwrap())
			.map_err(|error| error.to_string())
	})
}

/// Ask the bot to send each of `contents` as a file in the direct
/// conversation. The answer is the conversation's work directory.
fn send_pictures(world: &World, contents: &[&[u8]]) -> std::path::PathBuf {
	world.dm("reply:ready");
	world.await_line("direct", "ready");
	let work = std::fs::read_dir(world.rig.dir.join("work"))
		.unwrap()
		.flatten()
		.next()
		.unwrap()
		.path();
	let files: Vec<_> = (0..contents.len())
		.map(|place| work.join(format!("picture-{place}.bin")))
		.collect();
	for (file, content) in files.iter().zip(contents) {
		std::fs::write(file, content).unwrap();
	}
	let send = action("send", json!({"text": ["a picture"], "file": files}), &[]);
	world.dm(&format!("act:{}", json!([send])));
	work
}

#[test]
fn a_file_sent_in_a_direct_conversation_is_read_after_the_verb_exits() {
	let world = World::new("bot-direct-file");
	let bot = world.serve();
	// More than one read of the first source, so its copy is assembled in
	// order, and a second file, so each copy lands in its own place.
	let first: Vec<u8> = (0..150_000usize).map(|at| (at % 251) as u8).collect();
	let contents: [&[u8]; 2] = [&first, &[3; 700]];
	send_pictures(&world, &contents);
	// The reply follows the verb's exit, so its process is gone by now.
	world.await_line("direct", "exit=0");
	// The friend's session holds the line as received. The bot's own session
	// holds it as sent.
	for (peer, name) in [(1, "received"), (0, "sent")] {
		for (place, content) in contents.iter().enumerate() {
			let destination = world.fixture.temp.join(format!("{name}-{place}.bin"));
			let read = read_back(&world.fixture.peers[peer].link, place, &destination);
			assert_eq!(read.as_deref(), Ok(*content), "{name} {place}");
		}
	}
	world.stopped(bot);
	world.finish();
}

/// The session's wait for the sent line's answer expires, so the send pauses
/// and the verb gives its receipt back, which retires the paused job. The file
/// was kept when the line was sent, so the friend still reads it. The fault
/// counts each turn's own first line, so the picture is the third line.
#[test]
fn a_file_whose_send_paused_and_was_given_back_is_still_read() {
	let mut world = World::new("bot-direct-file-paused");
	world.restart_in_room("expire-line-observation@3");
	let bot = world.serve();
	let content = vec![9; 1000];
	let work = send_pictures(&world, &[&content]);
	world.await_line("direct", "a picture");
	let said = super::rig::eventually("the verb to report", || {
		std::fs::read_to_string(work.join("act-0.out"))
			.ok()
			.filter(|said| !said.is_empty())
	});
	assert!(said.contains(r#""receipt":"released""#), "{said}");
	world.stopped(bot);
	let read = read_back(
		&world.fixture.peers[1].link,
		0,
		&world.fixture.temp.join("received.bin"),
	);
	assert_eq!(read, Ok(content));
	world.finish();
}

/// With `fault` armed the session cannot copy the file, so nothing is sent
/// and the verb fails with the session's `reason`.
fn refused(name: &str, fault: &str, reason: &str) {
	let mut world = World::new(name);
	world.restart_in_room(fault);
	let bot = world.serve();
	let work = send_pictures(&world, &[&[7; 1000]]);
	world.await_line("direct", "exit=1");
	let said = std::fs::read_to_string(work.join("act-0.err")).unwrap();
	assert!(said.contains("the session did not apply the command: unsent"), "{said}");
	let printed = std::fs::read_to_string(work.join("act-0.out")).unwrap();
	assert!(printed.contains(reason), "{printed}");
	world.stopped(bot);
	assert_eq!(world.count("direct", "a picture"), 0, "the friend got no line");
	world.finish();
}

#[test]
fn a_file_whose_source_answers_short_is_not_sent() {
	refused(
		"bot-direct-file-short",
		"short-direct-copy",
		"upload source returned a piece of the wrong length",
	);
}

#[test]
fn a_file_copied_too_slowly_is_not_sent() {
	refused(
		"bot-direct-file-slow",
		"expire-direct-copy",
		"the session did not finish copying the files in the time their size allows",
	);
}
