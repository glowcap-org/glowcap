//! A room opens a thread when a main-stream line names its word, takes lines
//! into a thread only while it is open, and keeps the open set apart from the
//! window of kept lines. An opener of a word the room holds keeps it open, and
//! an opener of a word the room let go opens it again.
use super::*;
use crate::room::{
	act::Act,
	place::{Place, ThreadWord},
	threads::{MAX_OPEN, PublicationKey, Threads},
};
use crate::server::history::KeptLine;
use alloc::{sync::Arc, vec::Vec};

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
	let key = PublicationKey::from_bytes([7; PublicationKey::BYTES]);
	let thread = key.word();
	let alice = world.join(1, &entrance, "Alice").membership;
	say(&mut world, &entrance, alice, at(Place::Opens(thread))).unwrap();
	let mut restarted = World::new(false);
	let entrance = restarted.open(1, "Garden", RoomPolicy::Open);
	let alice = restarted.join(1, &entrance, "Alice").membership;
	let forgot = say(&mut restarted, &entrance, alice, at(Place::In(thread))).unwrap_err();
	assert!(forgot.reason().starts_with("thread-not-open"), "{}", forgot.reason());
	let absent = restarted
		.rooms
		.publish_thread(&entrance.room, alice, &key, watch("kept"), |_| ())
		.unwrap_err();
	assert!(absent.reason().starts_with("thread-not-open"));
	say(&mut restarted, &entrance, alice, at(Place::Opens(thread))).expect("the opener opens the word again");
	let published = restarted
		.rooms
		.publish_thread(&entrance.room, alice, &key, watch("kept"), |_| ())
		.unwrap();
	assert!(!published.inventory_changed, "no operator inventory lists a thread");
	say(&mut restarted, &entrance, alice, at(Place::In(thread))).expect("the thread takes lines again");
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

fn watch(name: &str) -> crate::room::links::LineLink {
	crate::room::links::LineLink::new("thread", &format!("ocapn://abc.tcp-testing-only/s/{name}")).unwrap()
}

#[test]
fn a_standing_link_outlives_its_opener_line_and_only_its_seat_can_change_it() {
	let mut world = World::new(true);
	let entrance = world.open(1, "Garden", RoomPolicy::Open);
	let room = &entrance.room;
	let alice = world.join(1, &entrance, "Alice").membership;
	let bob = world.join(2, &entrance, "Bob").membership;
	let publisher = PublicationKey::from_bytes([1; PublicationKey::BYTES]);
	let thread = publisher.word();
	let first = watch("first");
	assert!(
		world
			.rooms
			.publish_thread(room, alice, &publisher, first.clone(), |_| ())
			.is_err()
	);
	say(&mut world, &entrance, alice, at(Place::Opens(thread))).unwrap();
	let mut replaced = None;
	world
		.rooms
		.publish_thread(room, alice, &publisher, first.clone(), |id| replaced = Some(id))
		.unwrap();

	for _ in 0..2_000 {
		say(&mut world, &entrance, bob, Carried::default()).unwrap();
	}
	assert!(!texts(&world, &entrance, bob, None).contains(&Place::Opens(thread)));
	let cold = world.join(3, &entrance, "Reader").membership;
	let original = world.rooms.membership_author(room, alice).unwrap();
	let publications: Vec<_> = world.rooms.thread_publications(room, cold).unwrap().collect();
	assert_eq!(
		publications,
		[ThreadPublication {
			word: thread,
			author: original,
			nick: "Alice",
			link: &first
		}]
	);

	say(&mut world, &entrance, bob, at(Place::Opens(thread))).unwrap();
	assert!(
		world
			.rooms
			.publish_thread(room, bob, &publisher, watch("other-seat"), |_| ())
			.is_err()
	);
	let retry = world
		.rooms
		.publish_thread(room, alice, &publisher, first.clone(), |_| {
			panic!("duplicate observation")
		})
		.unwrap();
	assert!(retry.tells.is_empty());
	let next = watch("replacement");
	let mut current = None;
	let effects = world
		.rooms
		.publish_thread(room, alice, &publisher, next.clone(), |id| current = Some(id))
		.unwrap();
	assert!(!effects.tells.is_empty(), "a successor changes the standing row");
	assert!(
		world
			.rooms
			.end_thread_publication(room, thread, &replaced.unwrap())
			.tells
			.is_empty()
	);
	assert_eq!(
		world
			.rooms
			.thread_publications(room, cold)
			.unwrap()
			.next()
			.unwrap()
			.link,
		&next
	);
	assert!(
		!world
			.rooms
			.end_thread_publication(room, thread, &current.unwrap())
			.tells
			.is_empty()
	);
	assert!(world.rooms.thread_publications(room, cold).unwrap().next().is_none());

	let seat_guard = Arc::new(());
	world
		.rooms
		.publish_thread(room, alice, &publisher, first, |_| Arc::clone(&seat_guard))
		.unwrap();
	assert_eq!(Arc::strong_count(&seat_guard), 2);
	world.rooms.retire_membership(room, alice);
	assert_eq!(Arc::strong_count(&seat_guard), 1, "leaving cancels the room's monitor");
	assert!(world.rooms.thread_publications(room, cold).unwrap().next().is_none());
	let reseated = world.join(4, &entrance, "Alice").membership;
	assert_ne!(world.rooms.membership_author(room, reseated).unwrap(), original);
	assert!(
		world
			.rooms
			.publish_thread(room, alice, &publisher, next.clone(), |_| ())
			.is_err()
	);
	let other_key = PublicationKey::from_bytes([2; PublicationKey::BYTES]);
	say(&mut world, &entrance, bob, at(Place::Opens(thread))).unwrap();
	assert!(
		world
			.rooms
			.publish_thread(room, bob, &other_key, next.clone(), |_| ())
			.is_err()
	);
	world
		.rooms
		.publish_thread(room, reseated, &publisher, next, |_| ())
		.unwrap();
	assert_eq!(
		world
			.rooms
			.thread_publications(room, cold)
			.unwrap()
			.next()
			.unwrap()
			.nick,
		"Alice"
	);
}

#[test]
fn a_restored_word_has_no_publisher_and_retiring_a_word_retires_its_publication() {
	let mut world = World::new(true);
	let entrance = world.open(1, "Garden", RoomPolicy::Open);
	let alice = world.join(1, &entrance, "Alice").membership;
	let publisher = PublicationKey::from_bytes([1; PublicationKey::BYTES]);
	let thread = publisher.word();
	say(&mut world, &entrance, alice, at(Place::Opens(thread))).unwrap();
	world
		.rooms
		.publish_thread(&entrance.room, alice, &publisher, watch("first"), |_| ())
		.unwrap();
	let threads = world.rooms.history.as_ref().unwrap().threads(entrance.room.as_str());
	let mut index = history::Index::default();
	index
		.restore_room(entrance.room.as_str(), Vec::new(), 1_000, threads)
		.unwrap();

	let mut reopened = World::new(false);
	reopened.rooms = Rooms::new(Some(index), Default::default());
	let entrance = reopened.open(2, "Garden", RoomPolicy::Open);
	let room = &entrance.room;
	let alice = reopened.join(2, &entrance, "Alice").membership;
	assert!(
		reopened
			.rooms
			.thread_publications(room, alice)
			.unwrap()
			.next()
			.is_none()
	);
	say(&mut reopened, &entrance, alice, at(Place::In(thread))).unwrap();
	let thread_guard = Arc::new(());
	reopened
		.rooms
		.publish_thread(room, alice, &publisher, watch("new"), |_| Arc::clone(&thread_guard))
		.unwrap();

	for at_id in 2..=MAX_OPEN as u128 + 1 {
		say(&mut reopened, &entrance, alice, at(Place::Opens(word(at_id)))).unwrap();
	}
	assert_eq!(
		Arc::strong_count(&thread_guard),
		1,
		"retiring the word cancels its monitor"
	);
	assert!(
		reopened
			.rooms
			.thread_publications(room, alice)
			.unwrap()
			.next()
			.is_none()
	);
	assert!(
		reopened
			.rooms
			.publish_thread(room, alice, &publisher, watch("retired"), |_| ())
			.is_err()
	);
}
