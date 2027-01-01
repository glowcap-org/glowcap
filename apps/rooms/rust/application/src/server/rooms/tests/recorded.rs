//! A managed room opens as the authority records it, whether or not it is
//! live, so no live room contradicts the record its manager keeps.
use super::*;

const ID: &str = "~0000000000000000000000000000000a";

#[test]
fn a_recorded_managed_room_does_not_open_under_another_name_or_policy() {
	let mut world = World::new(false);
	world.register(ID, "Salon", RoomPolicy::Private);
	let open = |world: &mut World, name: &str, policy: RoomPolicy| {
		world.rooms.open(
			1,
			Open {
				name,
				policy,
				recovery: Some(ID),
				managed: true,
			},
			fresh(10),
			&world.authority,
			0,
		)
	};
	for (name, policy) in [("Salon", RoomPolicy::Open), ("Parlor", RoomPolicy::Private)] {
		let refused = open(&mut world, name, policy).err().unwrap();
		assert_eq!(
			refused.reason(),
			"this room is recorded with another name or policy, and its manager changes them",
			"{name} {policy:?}"
		);
	}
	assert!(
		world.rooms.enter("Salon", &world.authority).is_err(),
		"the room stays unlisted"
	);
	assert!(open(&mut world, "Salon", RoomPolicy::Private).is_ok());
}

#[test]
fn a_listed_managed_room_opens_again_under_its_own_key() {
	let mut world = World::new(false);
	world.register(ID, "Salon", RoomPolicy::Open);
	let open = |world: &mut World, recovery: &str| {
		world.rooms.open(
			1,
			Open {
				name: "Salon",
				policy: RoomPolicy::Open,
				recovery: Some(recovery),
				managed: true,
			},
			fresh(10),
			&world.authority,
			0,
		)
	};
	let recorded = open(&mut world, ID).expect("the record's own key opens it");
	let live = open(&mut world, ID).expect("and opens the live room again");
	assert_eq!(live.entrance.room, recorded.entrance.room);
	assert_eq!(
		open(&mut world, "~0000000000000000000000000000000b")
			.err()
			.unwrap()
			.code,
		Some(FailureCode::RoomExists),
		"another key meets the taken name"
	);
}
