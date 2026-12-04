//! What a turn asked from the bot's thread sends goes where it answers: a
//! file the agent sends back draws in the thread, not in the main chat.
use super::captp::{BOT, World, action};
use super::rig::eventually;
use super::session_rig::{attach, host, run_within};
use super::thread_lines::acp;
use rooms_application::room::place::Place;
use serde_json::json;
use std::time::Duration;

#[test]
fn a_file_sent_from_a_thread_turn_draws_in_the_thread() {
	let world = World::new("bot-thread-send");
	let bot = world.rig.serve_linked_at(&world.fixture.peers[0].link, acp(), None);
	world.room(&format!("@{BOT} reply:opened"));
	world.await_line("room", "opened");
	let word = eventually("the thread's opening line", || {
		world
			.seen()
			.into_iter()
			.find(|line| line.text == "opened")
			.and_then(|line| line.place.strip_prefix("opens:").map(str::to_owned))
	});
	let workdir = std::fs::read_dir(world.rig.dir.join("work"))
		.unwrap()
		.flatten()
		.next()
		.unwrap()
		.path();
	let attachment = workdir.join("note.txt");
	std::fs::write(&attachment, "a file from the thread").unwrap();
	let requests = json!([
		action("say", json!({"text": ["said in the thread"]}), &[]),
		action(
			"send",
			json!({"text": ["file in the thread"], "file": [attachment]}),
			&[]
		),
	]);
	let room = world.fixture.room_id(1);
	let place = Place::decode(&format!("in:{word}")).unwrap();
	let ask = format!("act:{requests}");
	run_within(Duration::from_secs(30), async {
		let runtime = host().await;
		let friend = attach(&runtime, &world.fixture.peers[1].link).await;
		friend
			.say(
				"thread-ask",
				&room,
				rooms_services::session::attached::Said::from(ask.as_str()).placed(place),
			)
			.await
			.unwrap();
		runtime.close(glowcap::PendingWork::Cancel).await.unwrap();
	});
	let sent = eventually("the file sent from the thread", || {
		world.seen().into_iter().find(|line| line.text == "file in the thread")
	});
	assert_eq!((sent.files, sent.place.as_str()), (1, format!("in:{word}").as_str()));
	let said = eventually("the line said from the thread", || {
		world.seen().into_iter().find(|line| line.text == "said in the thread")
	});
	assert_eq!(said.place, format!("in:{word}"));
	world.stopped(bot);
	world.finish();
}
