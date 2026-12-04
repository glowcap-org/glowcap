//! A room keeps a bounded number of threads open and lets the least recently
//! used go, while the bot keeps its thread's word. The bot's next answer in
//! the room opens the thread again under that word, so a member writing in
//! the agent's session reaches the agent again.
use super::captp::{BOT, World};
use super::rig::eventually;
use super::session_rig::{attach, host, run_within};
use super::thread_lines::acp;
use rooms_application::{
	failure::FailureCode,
	room::{
		place::{Place, ThreadWord},
		threads::MAX_OPEN,
	},
};
use rooms_platform::HostPlatform;
use rooms_services::session::attached::{EffectStatus, Error, Release, Said, View};
use std::time::Duration;

/// Say `text` at `place` as the other member and give its receipt back, so
/// many lines hold none of the session's places. The room's refusal of a
/// dispatched line leaves its receipt unknown, and reading the receipt's
/// result answers the refusal's code.
async fn say(
	view: &View<HostPlatform>,
	room: &str,
	operation: &str,
	text: &str,
	place: Place,
) -> Result<(), FailureCode> {
	let said = || Said::from(text).placed(place);
	let base = view.revision().await.unwrap();
	match view.say_at(operation, base, room, said()).await {
		Ok(EffectStatus::Committed) => {
			let released = view.release_line(operation, base, room, said()).await.unwrap();
			assert_eq!(released, Release::Released, "{operation}");
			Ok(())
		}
		Ok(EffectStatus::Unknown) => match view.keep_line(operation, base, room, said()).await {
			Err(Error::Peer(cause)) if let Some(code) = cause.failure_code() => Err(code),
			looked => panic!("{operation}: {looked:?}"),
		},
		sent => panic!("{operation}: {sent:?}"),
	}
}

/// The place of the line `text` the other member has seen.
fn place_of(world: &World, text: &str) -> String {
	eventually(&format!("the place of {text:?}"), || {
		world
			.seen()
			.into_iter()
			.find(|line| line.text == text)
			.map(|line| line.place)
	})
}

#[test]
fn a_thread_the_room_let_go_opens_again_with_the_bots_next_answer_in_the_room() {
	// The allowances are scaled so the many openers below are not paced.
	let world = World::serving("bot-thread-gone", &["--admission-scale=100"]);
	let bot = world.rig.serve_linked_at(&world.fixture.peers[0].link, acp(), None);
	world.room(&format!("@{BOT} reply:one"));
	world.await_line("room", "one");
	let word = place_of(&world, "one")
		.strip_prefix("opens:")
		.map(str::to_owned)
		.expect("the first answer opens the thread");
	let thread = Place::In(ThreadWord::new(&word).unwrap());
	let room = world.fixture.room_id(1);
	run_within(Duration::from_secs(120), async {
		let runtime = host().await;
		let friend = attach(&runtime, &world.fixture.peers[1].link).await;
		for n in 0..MAX_OPEN as u128 {
			let other = Place::Opens(ThreadWord::from_bits(n + 1));
			say(&friend, &room, &format!("fill-{n}"), "another thread", other)
				.await
				.unwrap();
		}
		let refused = say(&friend, &room, "gone", "reply:not heard", thread).await;
		assert_eq!(
			refused,
			Err(FailureCode::ThreadNotOpen),
			"the room still held the bot's thread"
		);
		say(&friend, &room, "mention", &format!("@{BOT} reply:two"), Place::Main)
			.await
			.unwrap();
		runtime.close(glowcap::PendingWork::Cancel).await.unwrap();
	});
	world.await_line("room", "two");
	assert_eq!(place_of(&world, "two"), format!("opens:{word}"));
	run_within(Duration::from_secs(60), async {
		let runtime = host().await;
		let friend = attach(&runtime, &world.fixture.peers[1].link).await;
		say(&friend, &room, "again", "reply:three", thread)
			.await
			.expect("the bot's answer opened its thread again");
		runtime.close(glowcap::PendingWork::Cancel).await.unwrap();
	});
	world.await_line("room", "three");
	assert_eq!(place_of(&world, "three"), format!("in:{word}"));
	world.stopped(bot);
	world.finish();
}
