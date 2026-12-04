//! A room opens a thread when a main-stream line names its word, takes lines
//! into a thread only while it is open, and keeps the open set apart from the
//! window of kept lines. An opener of a word the room holds keeps it open, and
//! an opener of a word the room let go opens it again.
use super::*;
use crate::room::{
	act::Act,
	place::{Place, ThreadWord},
	threads::{MAX_OPEN, Threads},
};
use crate::server::history::KeptLine;
use alloc::vec::Vec;

fn word(bits: u128) -> ThreadWord {
	ThreadWord::from_bits(bits)
}

fn at(place: Place) -> Carried {
	Carried {
		place,
		..Carried::default()
	}
}

fn act(verb: &str) -> Carried {
	Carried {
		place: Place::In(word(1)),
		act: Some(Act::new("ocapn://abc.tcp-testing-only/s/one", verb, b"3:b").unwrap()),
		..Carried::default()
	}
}

fn say(world: &mut World, entrance: &Entrance, member: MembershipKey, carried: Carried) -> Result<LineKey, Refusal> {
	world
		.rooms
		.post_delivered(&entrance.room, member, "hi", carried, 5, None)
		.map(|(line, _)| line)
}

fn texts(world: &World, entrance: &Entrance, member: MembershipKey, thread: Option<ThreadWord>) -> Vec<Place> {
	let rows = world.rooms.history(&entrance.room, member, thread).unwrap();
	rows.map(|row| row.place).collect()
}

#[test]
fn a_thread_opens_and_any_member_posts_in_it_while_it_is_open() {
	let mut world = World::new(true);
	let entrance = world.open(1, "Garden", RoomPolicy::Open);
	let alice = world.join(1, &entrance, "Alice").membership;
	let bob = world.join(2, &entrance, "Bob").membership;
	let opens = Place::Opens(word(1));
	let inside = Place::In(word(1));
	assert!(
		say(&mut world, &entrance, alice, at(inside))
			.unwrap_err()
			.reason()
			.starts_with("thread-not-open"),
		"a thread no one opened takes no line"
	);
	say(&mut world, &entrance, alice, at(opens)).unwrap();
	say(&mut world, &entrance, bob, at(opens)).expect("an open word's opener keeps it open");
	say(&mut world, &entrance, bob, at(inside)).unwrap();
	say(&mut world, &entrance, alice, at(inside)).unwrap();
	assert_eq!(
		texts(&world, &entrance, bob, None),
		[opens, opens],
		"the main stream holds the anchors only"
	);
	assert_eq!(
		texts(&world, &entrance, bob, Some(word(1))),
		[inside, inside],
		"a thread's history is its own lines"
	);
}

#[test]
fn an_act_goes_in_a_thread_and_is_said_once() {
	let mut world = World::new(true);
	let entrance = world.open(1, "Garden", RoomPolicy::Open);
	let alice = world.join(1, &entrance, "Alice").membership;
	say(&mut world, &entrance, alice, at(Place::Opens(word(1)))).unwrap();
	let in_main = Carried {
		place: Place::Main,
		..act("stop")
	};
	assert!(
		say(&mut world, &entrance, alice, in_main)
			.unwrap_err()
			.reason()
			.starts_with("act-refused"),
		"an act in the main stream is refused"
	);
	let line = say(&mut world, &entrance, alice, act("stop")).unwrap();
	for verb in ["edit", "refile"] {
		let args = [Value::Text("other".into())];
		let refused = world.rooms.line_verb(1, line, verb, &args, 0).unwrap_err();
		assert!(
			refused.reason().starts_with("act-refused"),
			"{verb}: {}",
			refused.reason()
		);
	}
	world.rooms.line_verb(1, line, "withdraw", &[] as &[Value], 0).unwrap();
}

#[test]
fn a_room_keeps_its_open_threads_past_the_window_and_across_a_restore() {
	let mut world = World::new(true);
	let entrance = world.open(1, "Garden", RoomPolicy::Open);
	let alice = world.join(1, &entrance, "Alice").membership;
	say(&mut world, &entrance, alice, at(Place::Opens(word(1)))).unwrap();
	for _ in 0..history::LINES_KEPT + 1 {
		say(&mut world, &entrance, alice, Carried::default()).unwrap();
	}
	assert_eq!(
		world
			.rooms
			.history(&entrance.room, alice, None)
			.unwrap()
			.filter(|row| row.place == Place::Opens(word(1)))
			.count(),
		0,
		"the opener left the window"
	);
	say(&mut world, &entrance, alice, at(Place::In(word(1)))).expect("the thread outlives its opener's row");
	let threads: Threads = world.rooms.history.as_ref().unwrap().threads(entrance.room.as_str());
	let rows: Vec<KeptLine> = world
		.rooms
		.history(&entrance.room, alice, None)
		.unwrap()
		.cloned()
		.collect();
	let mut index = history::Index::default();
	index
		.restore_room(entrance.room.as_str(), rows, 1_000, threads)
		.unwrap();
	let mut reopened = World::new(false);
	reopened.rooms = Rooms::new(Some(index), Default::default());
	let entrance = reopened.open(1, "Garden", RoomPolicy::Open);
	let alice = reopened.join(1, &entrance, "Alice").membership;
	say(&mut reopened, &entrance, alice, at(Place::In(word(1)))).expect("a restored room still has the thread open");
}

/// A room restarted without kept history holds no thread, and an opener of a
/// word it once held opens that thread again.
#[test]
fn a_room_restarted_without_history_takes_an_opener_of_a_word_it_forgot() {
	let mut world = World::new(false);
	let entrance = world.open(1, "Garden", RoomPolicy::Open);
	let alice = world.join(1, &entrance, "Alice").membership;
	say(&mut world, &entrance, alice, at(Place::Opens(word(1)))).unwrap();
	let mut restarted = World::new(false);
	let entrance = restarted.open(1, "Garden", RoomPolicy::Open);
	let alice = restarted.join(1, &entrance, "Alice").membership;
	let forgot = say(&mut restarted, &entrance, alice, at(Place::In(word(1)))).unwrap_err();
	assert!(forgot.reason().starts_with("thread-not-open"), "{}", forgot.reason());
	say(&mut restarted, &entrance, alice, at(Place::Opens(word(1)))).expect("the opener opens the word again");
	say(&mut restarted, &entrance, alice, at(Place::In(word(1)))).expect("the thread takes lines again");
}

#[test]
fn past_the_bound_the_stalest_thread_is_retired_and_its_lines_stay() {
	let mut world = World::new(true);
	let entrance = world.open(1, "Garden", RoomPolicy::Open);
	let alice = world.join(1, &entrance, "Alice").membership;
	for n in 0..MAX_OPEN as u128 {
		say(&mut world, &entrance, alice, at(Place::Opens(word(n + 1)))).unwrap();
	}
	say(&mut world, &entrance, alice, at(Place::In(word(1)))).unwrap();
	say(
		&mut world,
		&entrance,
		alice,
		at(Place::Opens(word(MAX_OPEN as u128 + 1))),
	)
	.unwrap();
	let retired = say(&mut world, &entrance, alice, at(Place::In(word(2)))).unwrap_err();
	assert!(
		retired.reason().starts_with("thread-not-open"),
		"the oldest last line was word 2"
	);
	say(&mut world, &entrance, alice, at(Place::In(word(1)))).expect("a recently used thread stays open");
	assert_eq!(texts(&world, &entrance, alice, Some(word(1))).len(), 2);
	say(&mut world, &entrance, alice, at(Place::Opens(word(2)))).expect("an opener opens a retired word again");
	say(&mut world, &entrance, alice, at(Place::In(word(2)))).expect("the reopened thread takes lines");
}
