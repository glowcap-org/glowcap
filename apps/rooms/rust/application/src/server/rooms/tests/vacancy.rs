//! A dropped seat holds an empty room, and leaving gives it up.
use super::*;
use core::slice;

const PRIVATE: RoomPolicy = RoomPolicy::Private;
const HELD: u64 = seat_held_ms(PRIVATE);
const DEN: &str = "~00000000000000000000000000000007";

impl World {
	/// How long the room has left at `now`, or none while it waits for nothing.
	fn left(&self, room: &RoomKey, now: u64) -> Option<u64> {
		self.rooms.vacancy_left(room, now)
	}
	/// A private room the server document names, opened by `c`.
	fn den(&mut self, c: u32) -> Entrance {
		self.register(DEN, "den", PRIVATE);
		self.reopen(c, &RoomKey::managed(DEN))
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
	let entrance = world.den(1);
	let room = entrance.room.clone();
	assert_eq!(world.left(&room, 0), Some(HELD), "an opened room waits for its opener");
	world.enter(1, &entrance, "Alice");
	assert_eq!(world.left(&room, 0), None);
	world.rooms.connection_closed(1, 1000);
	assert_eq!(world.rooms.next_vacancy_deadline(), Some(1000 + HELD));
	assert!(world.rooms.vacated(999 + HELD).is_empty());
	assert_eq!(world.rooms.vacated(1000 + HELD), slice::from_ref(&room));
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
	let entrance = world.den(1);
	let room = entrance.room.clone();
	let alice = world.enter(1, &entrance, "Alice");
	world.enter(2, &entrance, "Bob");
	world.rooms.connection_closed(2, 1000);
	world.rooms.leave(&room, alice).unwrap();
	assert_eq!(world.left(&room, 2000), Some(HELD - 1000), "Bob can still come back");
	let entrance = world.reopen(3, &room);
	let bob = world.enter(3, &entrance, "Bob");
	let again = world.enter(1, &entrance, "Alice");
	world.rooms.leave(&room, bob).unwrap();
	world.rooms.leave(&room, again).unwrap();
	let late = 1000 + HELD;
	assert_eq!(world.left(&room, late), Some(0));
}

#[test]
fn stepping_out_holds_the_seat_as_a_lost_connection_does() {
	let mut world = World::new(false);
	let entrance = world.den(1);
	let alice = world.enter(1, &entrance, "Alice");
	world.enter(2, &entrance, "Bob");
	let effects = world.rooms.step_out(&entrance.room, alice, 7);
	assert!(matches!(notices(&effects, 2)[0], Notice::Offline { count: 1, .. }));
	let bob = world.rooms.rooms[&entrance.room].members[0].key;
	world.rooms.leave(&entrance.room, bob).unwrap();
	assert_eq!(world.left(&entrance.room, 7), Some(HELD));
}

#[test]
fn a_member_who_returns_and_then_leaves_holds_nothing() {
	let mut world = World::new(false);
	let entrance = world.den(1);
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
	let entrance = world.den(1);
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
fn every_kind_of_room_waits_for_its_seats() {
	for policy in [RoomPolicy::Open, RoomPolicy::Moderated, RoomPolicy::Private] {
		let mut world = World::new(false);
		world.register(DEN, "Garden", policy);
		let room = RoomKey::managed(DEN);
		let asked = Open {
			recovery: Some(DEN),
			..open("Garden", policy)
		};
		let opened = world.rooms.open(1, asked, fresh(1), &world.authority, 0).unwrap();
		world.enter(1, &opened.entrance, "Alice");
		world.rooms.connection_closed(1, 9);
		assert_eq!(world.left(&room, 9), Some(seat_held_ms(policy)), "{policy:?}");
	}
}

#[test]
fn a_room_with_nothing_to_delete_waits_for_nothing() {
	let mut world = World::new(false);
	let entrance = world.open(1, "Garden", RoomPolicy::Open);
	world.enter(1, &entrance, "Alice");
	world.rooms.connection_closed(1, 0);
	assert_eq!(world.rooms.next_vacancy_deadline(), None);
	world.open(2, "Orchard", RoomPolicy::Open);
	assert_eq!(
		world.rooms.next_vacancy_deadline(),
		Some(seat_held_ms(RoomPolicy::Open))
	);
	world.rooms.connection_closed(2, 1);
	assert_eq!(world.rooms.next_vacancy_deadline(), None, "its opener went");
}

#[test]
fn a_restart_holds_every_room_the_document_names_until_it_names_them_no_more() {
	let mut world = World::new(false);
	world.register(DEN, "den", PRIVATE);
	let garden = "~00000000000000000000000000000009";
	world.register(garden, "Garden", RoomPolicy::Open);
	world.rooms.follow_authority(&world.authority, 10);
	assert_eq!(
		world.rooms.vacated(10 + HELD),
		[RoomKey::managed(DEN), RoomKey::managed(garden)]
	);
	world.rooms.follow_authority(&world.authority, 20);
	assert_eq!(
		world.left(&RoomKey::managed(DEN), 10),
		Some(HELD),
		"a later change starts no new wait"
	);
	world.rooms.wait_again(&RoomKey::managed(DEN), &world.authority, 500);
	assert_eq!(world.rooms.vacated(10 + HELD), [RoomKey::managed(garden)]);
	world.rooms.follow_authority(&authority(), 30);
	assert_eq!(world.rooms.next_vacancy_deadline(), None);
}

#[test]
fn an_empty_public_room_keeps_its_name_for_whoever_returns() {
	let mut world = World::new(true);
	let entrance = world.open(1, "Garden", RoomPolicy::Open);
	let alice = world.enter(1, &entrance, "Alice");
	world.rooms.post(&entrance.room, alice, "hello", 0).unwrap();
	world.rooms.connection_closed(1, 0);
	assert_eq!(world.left(&entrance.room, 0), Some(seat_held_ms(RoomPolicy::Open)));
	let den = RoomKey::managed(DEN);
	let taken = |world: &World, own: Option<&RoomKey>| (world.rooms).listed_name_taken("garden", own, &world.authority);
	assert!(taken(&world, None), "a bridge or another server's room");
	assert!(taken(&world, Some(&den)), "a managed room taking the name");
	assert!(!taken(&world, Some(&entrance.room)));
	let again = world.open(2, "Garden", RoomPolicy::Open);
	assert_eq!(again.room, entrance.room);
	assert!(taken(&world, Some(&entrance.room)), "a live room is already open");
}
