//! A public entrance means what the room's name offers the public now: its
//! gate closes for anyone not seated when the policy stops offering the kind
//! the entrance was minted with.
use super::*;

const ID: &str = "~00000000000000000000000000000009";

/// A live managed room under `policy`, and the by-name entrance it offers.
fn live(world: &mut World, policy: RoomPolicy) -> Entrance {
	world.register(ID, "Salon", policy);
	let dormant = world.rooms.enter("salon", &world.authority).unwrap();
	world.join(1, &dormant, "Owner");
	let entrance = world.rooms.enter("salon", &world.authority).unwrap();
	assert_eq!(
		entrance.gate,
		Gate::Public,
		"a live listed room enters by its public gate"
	);
	entrance
}

fn repolicy(world: &mut World, name: &str, policy: RoomPolicy) {
	world.authority = world
		.authority
		.with_managed_room_policy(ID, name, policy)
		.unwrap()
		.unwrap();
	world.rooms.policy_changed(ID, &world.authority).unwrap();
}

/// The room does not eject a member through a gate that closed, and the pass
/// holds for the kind the member is seated as. A participant entrance does not
/// seat a stranger, or someone who has since taken a watching seat.
#[test]
fn an_open_rooms_participant_entrance_closes_when_the_room_turns_moderated() {
	let mut world = World::new(false);
	let entrance = live(&mut world, RoomPolicy::Open);
	assert_eq!(entrance.kind, MembershipKind::Participant);
	let seated = world.join(2, &entrance, "Bob");
	assert_eq!(seated.kind, MembershipKind::Participant);
	repolicy(&mut world, "Salon", RoomPolicy::Moderated);
	assert!(
		!world.rooms.offered(&entrance, &world.authority),
		"the entrance seats nobody new"
	);
	assert!(
		!world.rooms.gate_open(3, &entrance, &world.authority),
		"a stranger is refused"
	);
	assert!(
		world.rooms.gate_open(2, &entrance, &world.authority),
		"a member seated through it passes"
	);
	let subscribe = |world: &mut World, connection: u32, nick: &str| {
		world
			.rooms
			.subscribe(
				connection,
				&entrance,
				nick,
				"i",
				None,
				"s",
				None,
				&mut world.directory,
				unproved,
				&world.authority,
				Some(fresh(9)),
			)
			.unwrap_err()
			.refusal
			.reason()
	};
	let withdrawn = "no-such-room: this room entrance is no longer offered";
	assert_eq!(subscribe(&mut world, 3, "Eve"), withdrawn);
	let watching = world.rooms.enter("Salon", &world.authority).unwrap();
	assert_eq!(
		watching.kind,
		MembershipKind::Observer,
		"the name now offers a watching seat"
	);
	world.join(2, &watching, "Bob");
	assert!(
		!world.rooms.gate_open(2, &entrance, &world.authority),
		"Bob now sits as an observer, which the participant entrance does not offer"
	);
	assert_eq!(subscribe(&mut world, 2, "Bob"), withdrawn);
	assert!(world.rooms.gate_open(2, &watching, &world.authority));
}

/// An entrance means what the name offers now, so an observer entrance to a
/// room that has since opened to speakers closes as well: the holder enters
/// again and is seated as what the name offers.
#[test]
fn a_moderated_rooms_observer_entrance_closes_when_the_room_opens() {
	let mut world = World::new(false);
	let entrance = live(&mut world, RoomPolicy::Moderated);
	assert_eq!(entrance.kind, MembershipKind::Observer);
	repolicy(&mut world, "Salon", RoomPolicy::Open);
	assert!(!world.rooms.gate_open(3, &entrance, &world.authority));
	assert_eq!(
		world.rooms.enter("Salon", &world.authority).unwrap().kind,
		MembershipKind::Participant
	);
}

/// A managed room's generation starts again when the room is forgotten and
/// registered again. An entrance from the earlier registration is open only
/// where it is what the room offers the public now.
#[test]
fn an_entrance_from_before_a_forget_means_what_the_room_offers_now() {
	for (again, offered) in [
		(RoomPolicy::Moderated, false),
		(RoomPolicy::Private, false),
		(RoomPolicy::Open, true),
	] {
		let mut world = World::new(false);
		world.register(ID, "Salon", RoomPolicy::Open);
		let entrance = world.rooms.enter("salon", &world.authority).unwrap();
		assert_eq!(
			entrance.gate,
			Gate::Managed {
				id: ID.into(),
				generation: 1
			}
		);
		assert_eq!(entrance.kind, MembershipKind::Participant);
		world.authority = world.authority.with_room_forgotten(ID).unwrap().unwrap();
		assert!(
			!world.rooms.offered(&entrance, &world.authority),
			"a forgotten room offers nothing"
		);
		world.register(ID, "Salon", again);
		assert_eq!(
			world.authority.managed_room(ID).unwrap().generation,
			1,
			"the generation starts again"
		);
		assert_eq!(world.rooms.offered(&entrance, &world.authority), offered, "{again:?}");
	}
}

/// A proved peer that minted an invitation and claims it again from a new
/// connection takes its seat through it. Leaving the old seat ends what that
/// seat let in, so the claim is admitted before the old seat goes.
#[test]
fn a_reconnecting_minter_is_seated_by_its_own_invitation() {
	let mut world = World::new(false);
	let entrance = world.open(1, "Garden", RoomPolicy::Private);
	let ada = world.join(1, &entrance, "Ada").membership;
	let minted = world
		.rooms
		.mint_invitation(&entrance.room, ada, MembershipKind::Participant)
		.unwrap();
	let claimed = world
		.rooms
		.claim_invitation(minted, "0123456789abcdef0123456789abcdef")
		.unwrap();
	let seated = world
		.rooms
		.subscribe(
			2,
			&claimed,
			"Ada",
			"new-inbox",
			None,
			"new-seat",
			None,
			&mut world.directory,
			|connection| matches!(connection, 1 | 2).then_some("one peer"),
			&world.authority,
			None,
		)
		.map_err(|refused| refused.refusal)
		.expect("the minter's own invitation seats its reconnect");
	assert!(
		world.rooms.membership_kind(&entrance.room, ada).is_err(),
		"the old seat went"
	);
	assert!(world.rooms.membership_kind(&entrance.room, seated.membership).is_ok());
	assert_eq!(world.rooms.member_count(&entrance.room), 1);
}

/// A forget checks that a room is empty before it saves the removal, so nobody
/// may join between the two.
#[test]
fn a_live_room_seats_nobody_while_it_is_being_forgotten() {
	let mut world = World::new(false);
	let entrance = live(&mut world, RoomPolicy::Open);
	let join = |world: &mut World| {
		world.rooms.subscribe(
			2,
			&entrance,
			"Bob",
			"bob-inbox",
			None,
			"bob-seat",
			None,
			&mut world.directory,
			unproved,
			&world.authority,
			Some(fresh(200)),
		)
	};
	world.rooms.hold_history_delete(entrance.room.clone());
	let Err(refused) = join(&mut world) else {
		panic!("a room being forgotten took a member");
	};
	assert_eq!(refused.refusal.code, Some(FailureCode::AdmissionBusy));
	world.rooms.release_history_delete();
	assert!(join(&mut world).is_ok(), "a removal that failed leaves the room open");
}
