//! A line's id is durable for the room's lifetime: history rows carry the id
//! live notices carry, and a room reopened over kept history numbers on from
//! its highest id.
use super::*;
use crate::server::history::KeptLine;

/// The id a said line's notice carries.
fn said_id(mutation: &Mutation<u32, &'static str>) -> u64 {
	match &mutation.effects.tells[0].notice {
		Notice::Line {
			marker: Some((ChangeKind::Said, id)),
			..
		} => id.get(),
		_ => panic!("a said line"),
	}
}

#[test]
fn history_rows_share_the_ids_of_the_live_lines_and_a_reopened_room_numbers_on() {
	let mut world = World::new(true);
	let entrance = world.open(1, "Garden", RoomPolicy::Open);
	let alice = world.join(1, &entrance, "Alice").membership;
	let live: alloc::vec::Vec<u64> = ["one", "two", "three"]
		.iter()
		.map(|text| said_id(&world.rooms.post(&entrance.room, alice, text, 5).unwrap().1))
		.collect();
	assert_eq!(live, [1, 2, 3]);
	let rows: alloc::vec::Vec<KeptLine> = world
		.rooms
		.history(&entrance.room, alice, None)
		.unwrap()
		.cloned()
		.collect();
	assert_eq!(
		rows.iter().map(|row| row.id.get()).collect::<alloc::vec::Vec<_>>(),
		live
	);

	// A new server over the same kept rows: its room opens again with no
	// members and none of the earlier line references.
	let mut index = history::Index::default();
	index
		.restore_room(
			entrance.room.as_str(),
			rows,
			1,
			crate::room::threads::Threads::default(),
		)
		.unwrap();
	let mut reopened = World::new(false);
	reopened.rooms = Rooms::new(Some(index), Default::default());
	let entrance = reopened.open(1, "Garden", RoomPolicy::Open);
	let alice = reopened.join(1, &entrance, "Alice").membership;
	let (line, mutation) = reopened.rooms.post(&entrance.room, alice, "four", 6).unwrap();
	assert_eq!(
		said_id(&mutation),
		4,
		"the first new line takes the highest kept id plus one"
	);
	let ids: alloc::vec::Vec<u64> = reopened
		.rooms
		.history(&entrance.room, alice, None)
		.unwrap()
		.map(|row| row.id.get())
		.collect();
	assert_eq!(ids, [1, 2, 3, 4]);
	// Only the line this generation said answers an edit.
	assert!(reopened.rooms.line_answers(line));
}

#[test]
fn rooms_number_independently_and_a_restart_reserves_a_new_floor() {
	let mut world = World::new(false);
	world.rooms = Rooms::numbered(None, Default::default(), LineNumbers::new(100..103).unwrap());
	world.register("~00000000000000000000000000000001", "Garden", RoomPolicy::Open);
	let garden = world.rooms.enter("Garden", &world.authority).unwrap();
	let shed = world.open(1, "Shed", RoomPolicy::Open);
	let alice = world.join(1, &garden, "Alice").membership;
	let bob = world.join(2, &shed, "Bob").membership;
	let first = world.rooms.post(&garden.room, alice, "one", 5).unwrap().1;
	let second = world.rooms.post(&shed.room, bob, "two", 5).unwrap().1;
	let third = world.rooms.post(&garden.room, alice, "three", 5).unwrap().1;
	assert_eq!([said_id(&first), said_id(&second), said_id(&third)], [100, 100, 101]);
	let last = world.rooms.post(&garden.room, alice, "last", 5).unwrap().1;
	assert_eq!(said_id(&last), 102);
	assert!(world.rooms.post(&garden.room, alice, "exhausted", 5).is_err());

	// The notices can be visible before the writer records their rows.
	// The next startup owns another range even if not one row was saved.
	let mut restarted = World::new(false);
	restarted.rooms = Rooms::numbered(None, Default::default(), LineNumbers::new(103..106).unwrap());
	restarted.authority = world.authority;
	let garden = restarted.rooms.enter("Garden", &restarted.authority).unwrap();
	let alice = restarted.join(1, &garden, "Alice").membership;
	let after = restarted.rooms.post(&garden.room, alice, "three", 5).unwrap().1;
	assert_eq!(said_id(&after), 103);
}

#[test]
fn a_dormant_durable_room_keeps_its_mark_without_a_retained_row() {
	for keep_history in [false, true] {
		let mut world = World::new(false);
		world.rooms = Rooms::numbered(
			keep_history.then(history::Index::default),
			Default::default(),
			LineNumbers::new(100..110).unwrap(),
		);
		world.register("~00000000000000000000000000000001", "Garden", RoomPolicy::Open);
		let entrance = world.rooms.enter("Garden", &world.authority).unwrap();
		let alice = world.join(1, &entrance, "Alice").membership;
		let (key, sent) = world.rooms.post(&entrance.room, alice, "withdrawn", 5).unwrap();
		assert_eq!(said_id(&sent), 100);
		world.rooms.line_verb(1, key, "withdraw", &[] as &[Value], 0).unwrap();
		if let Some(index) = &world.rooms.history {
			assert_eq!(index.rooms(), 0, "line numbering does not occupy a retention slot");
		}
		world.rooms.retire_membership(&entrance.room, alice);
		assert!(!world.rooms.rooms.contains_key(&entrance.room));
		let alice = world.join(1, &entrance, "Alice").membership;
		let new = world.rooms.post(&entrance.room, alice, "next", 5).unwrap().1;
		assert_eq!(said_id(&new), 101);
	}
}
