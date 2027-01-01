//! A post repeated under its operation name is answered with the line the
//! first one made. The table holds every asker against one named line.
use super::*;

/// Connections 1 and 2 proved one peer, 3 proved another, and the rest none.
fn proved(connection: u32) -> Option<&'static str> {
	match connection {
		1 | 2 => Some("alice's peer"),
		3 => Some("bob's peer"),
		_ => None,
	}
}

fn seat(world: &mut World, connection: u32, entrance: &Entrance, nick: &str) -> MembershipKey {
	let inbox: &'static str = alloc::boxed::Box::leak(format!("{nick}-{connection}").into_boxed_str());
	world
		.rooms
		.subscribe(
			connection,
			entrance,
			nick,
			inbox,
			None,
			"seat",
			None,
			&mut world.directory,
			proved,
			&world.authority,
			None,
		)
		.unwrap_or_else(|refused| panic!("{}", refused.refusal))
		.membership
}

fn say(world: &mut World, room: &RoomKey, seat: MembershipKey, caller: u32, text: &str, name: &str) -> LineKey {
	let (line, mut mutation) = world
		.rooms
		.post_delivered(room, seat, text, Default::default(), 1, None)
		.unwrap();
	world.rooms.correlate(room, seat, caller, name, line, &mut mutation);
	line
}

/// A room where Alice, Bob, and Carol sit, and Alice said one line as "op".
fn garden() -> (World, Entrance, [MembershipKey; 3], LineKey) {
	let mut world = World::new(false);
	let entrance = world.open(9, "Garden", RoomPolicy::Open);
	let alice = seat(&mut world, 1, &entrance, "Alice");
	let bob = seat(&mut world, 3, &entrance, "Bob");
	let carol = seat(&mut world, 5, &entrance, "Carol");
	let line = say(&mut world, &entrance.room, alice, 1, "hello", "op");
	(world, entrance, [alice, bob, carol], line)
}

#[test]
fn only_the_lines_own_author_on_its_own_connection_is_answered() {
	let (world, entrance, [alice, bob, carol], line) = garden();
	// (seat, calling connection, name) and whether the room answers.
	let table = [
		(alice, 1, "op", true),
		(alice, 1, "another", false),
		// A delegated caller holds the seat's reference, not its inbox.
		(alice, 3, "op", false),
		(bob, 3, "op", false),
		(carol, 5, "op", false),
	];
	for (seat, caller, name, answered) in table {
		let found = world.rooms.repeated(&entrance.room, seat, caller, name, "hello");
		assert_eq!(
			found.as_ref().map(|found| found.as_ref().unwrap().0),
			answered.then_some(line),
			"{caller} {name}"
		);
		if let Some(Ok((_, effects))) = found {
			assert_eq!(effects.tells.len(), 1);
			assert!(matches!(
				notices(&effects, caller)[0],
				Notice::CorrelatedLine { operation, line, marker: Some((ChangeKind::Said, _)), .. }
					if operation == name && line.text == "hello"
			));
		}
	}
}

#[test]
fn a_proved_peer_is_answered_on_its_next_seat_and_an_unproved_one_is_not() {
	let (mut world, entrance, [_, _, carol], line) = garden();
	say(&mut world, &entrance.room, carol, 5, "from carol", "carol-op");
	world.rooms.connection_closed(1, 0);
	world.rooms.connection_closed(5, 0);
	let alice = seat(&mut world, 2, &entrance, "Alice");
	let carol = seat(&mut world, 6, &entrance, "Carol");
	assert_eq!(
		world
			.rooms
			.repeated(&entrance.room, alice, 2, "op", "hello")
			.map(|found| found.unwrap().0),
		Some(line)
	);
	assert!(
		world
			.rooms
			.repeated(&entrance.room, carol, 6, "carol-op", "from carol")
			.is_none()
	);
}

#[test]
fn an_edited_line_answers_with_its_words_now() {
	let (mut world, entrance, [alice, ..], line) = garden();
	world
		.rooms
		.line_verb(1, line, "edit", &[Value::Text("hello again".into())], 0)
		.unwrap();
	let (_, effects) = world
		.rooms
		.repeated(&entrance.room, alice, 1, "op", "hello")
		.unwrap()
		.unwrap();
	assert!(matches!(notices(&effects, 1)[0], Notice::CorrelatedLine { line, .. } if line.text == "hello again"));
}

#[test]
fn other_words_under_a_held_name_are_refused() {
	let (mut world, entrance, [alice, ..], line) = garden();
	let other = world.rooms.repeated(&entrance.room, alice, 1, "op", "goodbye");
	assert!(matches!(other, Some(Err(Differs))));
	// An edit does not change what the post carried.
	world
		.rooms
		.line_verb(1, line, "edit", &[Value::Text("hello again".into())], 0)
		.unwrap();
	let edited = world.rooms.repeated(&entrance.room, alice, 1, "op", "hello again");
	assert!(matches!(edited, Some(Err(Differs))));
}

#[test]
fn a_line_that_was_taken_back_or_left_the_window_holds_no_name() {
	let (mut world, entrance, [alice, ..], line) = garden();
	let args: [Value; 0] = [];
	world.rooms.line_verb(1, line, "withdraw", &args, 0).unwrap();
	assert!(world.rooms.repeated(&entrance.room, alice, 1, "op", "hello").is_none());

	let (mut world, entrance, [alice, ..], _) = garden();
	for _ in 0..history::LINES_KEPT {
		world
			.rooms
			.post_delivered(&entrance.room, alice, "later", Default::default(), 1, None)
			.unwrap();
	}
	assert!(world.rooms.repeated(&entrance.room, alice, 1, "op", "hello").is_none());
}

#[test]
fn a_name_stays_with_the_first_line_it_named() {
	let (mut world, entrance, [alice, ..], line) = garden();
	let second = say(&mut world, &entrance.room, alice, 1, "a second line", "op");
	assert_ne!(second, line);
	assert_eq!(
		world
			.rooms
			.repeated(&entrance.room, alice, 1, "op", "hello")
			.map(|found| found.unwrap().0),
		Some(line)
	);
}
