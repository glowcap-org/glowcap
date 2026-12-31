//! A dropped seat holds an empty private room, and leaving gives it up.
use super::*;
use core::slice;

const PRIVATE: RoomPolicy = RoomPolicy::Private;

impl World {
	/// How long the room has left at `now`, or none while it waits for nothing.
	fn left(&self, room: &RoomKey, now: u64) -> Option<u64> {
		self.rooms.vacancy_left(room, now)
	}
	/// Open the room again with the key its creator keeps.
	fn reopen(&mut self, c: u32, room: &RoomKey) -> Entrance {
		let recovery = Some(room.as_str());
		let asked = Open {
			recovery,
			..open("den", PRIVATE)
		};
		(self.rooms.open(c, asked, fresh(c * 10), &self.authority, 0))
			.unwrap()
			.entrance
	}
	fn enter(&mut self, c: u32, entrance: &Entrance, nick: &str) -> MembershipKey {
		self.join(c, entrance, nick).membership
	}
}

#[test]
fn a_dropped_seat_holds_the_room_until_its_lease_runs_out() {
	let mut world = World::new(false);
	let entrance = world.open(1, "den", PRIVATE);
	let room = entrance.room.clone();
	assert_eq!(
		world.left(&room, 0),
		Some(SEAT_HELD_MS),
		"an opened room waits for its opener"
	);
	world.enter(1, &entrance, "Alice");
	assert_eq!(world.left(&room, 0), None);
	world.rooms.connection_closed(1, 1000);
	assert_eq!(world.rooms.next_vacancy_deadline(), Some(1000 + SEAT_HELD_MS));
	assert!(world.rooms.vacated(999 + SEAT_HELD_MS).is_empty());
	assert_eq!(world.rooms.vacated(1000 + SEAT_HELD_MS), slice::from_ref(&room));
	let entrance = world.reopen(2, &room);
	world.enter(2, &entrance, "Alice");
	assert_eq!(
		world.rooms.next_vacancy_deadline(),
		None,
		"whoever returns ends the wait"
	);
}

#[test]
fn the_last_seat_given_up_ends_the_room_at_once_unless_another_is_held() {
	let mut world = World::new(false);
	let entrance = world.open(1, "den", PRIVATE);
	let room = entrance.room.clone();
	let alice = world.enter(1, &entrance, "Alice");
	world.enter(2, &entrance, "Bob");
	world.rooms.connection_closed(2, 1000);
	world.rooms.leave(&room, alice).unwrap();
	assert_eq!(
		world.left(&room, 2000),
		Some(SEAT_HELD_MS - 1000),
		"Bob can still come back"
	);
	let entrance = world.reopen(3, &room);
	let bob = world.enter(3, &entrance, "Bob");
	let again = world.enter(1, &entrance, "Alice");
	world.rooms.leave(&room, bob).unwrap();
	world.rooms.leave(&room, again).unwrap();
	let late = 1000 + SEAT_HELD_MS;
	assert_eq!(world.left(&room, late), Some(0));
}

#[test]
fn stepping_out_holds_the_seat_as_a_lost_connection_does() {
	let mut world = World::new(false);
	let entrance = world.open(1, "den", PRIVATE);
	let alice = world.enter(1, &entrance, "Alice");
	world.enter(2, &entrance, "Bob");
	let effects = world.rooms.step_out(&entrance.room, alice, 7);
	assert!(matches!(notices(&effects, 2)[0], Notice::Offline { count: 1, .. }));
	let bob = world.rooms.rooms[&entrance.room].members[0].key;
	world.rooms.leave(&entrance.room, bob).unwrap();
	assert_eq!(world.left(&entrance.room, 7), Some(SEAT_HELD_MS));
}

#[test]
fn a_member_who_returns_and_then_leaves_holds_nothing() {
	let mut world = World::new(false);
	let entrance = world.open(1, "den", PRIVATE);
	let room = entrance.room.clone();
	world.enter(1, &entrance, "Alice");
	world.rooms.connection_closed(1, 1000);
	let entrance = world.reopen(2, &room);
	let alice = world.enter(2, &entrance, "alice");
	world.rooms.leave(&room, alice).unwrap();
	assert_eq!(world.left(&room, 2000), Some(0));
}

#[test]
fn a_member_who_steps_out_to_change_name_is_not_also_offline() {
	let mut world = World::new(false);
	let entrance = world.open(1, "den", PRIVATE);
	let room = entrance.room.clone();
	let alice = world.enter(1, &entrance, "Alice");
	let bob = world.enter(2, &entrance, "Bob");
	world.rooms.step_out(&room, alice, 7);
	let renamed = world.join(1, &entrance, "Ada");
	assert!(
		(notices(&renamed.effects, 2).iter()).any(|notice| matches!(notice, Notice::Forgotten(old) if old == "Alice"))
	);
	assert!(world.rooms.rooms[&room].offline.is_empty());
	world.rooms.leave(&room, bob).unwrap();
	world.rooms.leave(&room, renamed.membership).unwrap();
	assert_eq!(world.left(&room, 8), Some(0), "the name left behind holds no seat");
}

#[test]
fn a_listed_room_is_never_held_and_never_due() {
	let mut world = World::new(false);
	let entrance = world.open(1, "Garden", RoomPolicy::Open);
	world.enter(1, &entrance, "Alice");
	world.rooms.connection_closed(1, 0);
	assert_eq!(world.rooms.next_vacancy_deadline(), None);
}

#[test]
fn a_restart_holds_every_private_room_and_a_listed_one_stops_waiting() {
	let mut world = World::new(false);
	let key = String::from(fresh(5).private_key.as_str());
	world.register(&key, "den", PRIVATE);
	world.register("~00000000000000000000000000000009", "Garden", RoomPolicy::Open);
	world.rooms.hold_private(&world.authority, 10);
	let room = RoomKey::managed(&key);
	assert_eq!(world.rooms.vacated(10 + SEAT_HELD_MS), slice::from_ref(&room));
	world.rooms.hold_private(&world.authority, 20);
	assert_eq!(
		world.left(&room, 10),
		Some(SEAT_HELD_MS),
		"a later change starts no new wait"
	);
	world.authority = authority();
	world.register(&key, "den", RoomPolicy::Open);
	world.rooms.hold_private(&world.authority, 30);
	assert_eq!(world.rooms.next_vacancy_deadline(), None);
}
