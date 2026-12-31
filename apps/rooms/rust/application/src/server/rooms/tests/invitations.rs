//! An invitation admits one claimant and ends with its minter, and every
//! claim or seat it can no longer give says so with the catalog's code.
use super::*;

#[test]
fn invitations_admit_one_claimant_and_end_with_their_minter() {
	let mut world = World::new(false);
	let entrance = world.open(1, "Secret", RoomPolicy::Private);
	assert!(!world.rooms.public_name_taken("secret"));
	let alice = world.join(1, &entrance, "Alice").membership;
	let invitation = world
		.rooms
		.mint_invitation(&entrance.room, alice, MembershipKind::Observer)
		.unwrap();
	assert!(world.rooms.claim_invitation(invitation, "short").is_err());
	let receipt = "0123456789abcdef0123456789abcdef";
	let claimed = world.rooms.claim_invitation(invitation, receipt).unwrap();
	assert_eq!(claimed.kind, MembershipKind::Observer);
	assert!(matches!(claimed.gate, Gate::Invitation(_)));
	assert_eq!(
		world
			.rooms
			.claim_invitation(invitation, "ffffffffffffffffffffffffffffffff")
			.unwrap_err()
			.reason(),
		"invitation-ended: this room invitation was claimed already"
	);
	// The same receipt claims again after a lost answer; one seat is admitted.
	let again = world.rooms.claim_invitation(invitation, receipt).unwrap();
	let seated = world.join(2, &again, "Bob");
	assert_eq!(seated.kind, MembershipKind::Observer);
	let refused = world
		.rooms
		.subscribe(
			3,
			&claimed,
			"Carol",
			"i",
			None,
			"s",
			None,
			&mut world.directory,
			unproved,
			&world.authority,
			None,
		)
		.unwrap_err();
	// A spent invitation says so, with its catalog's next step.
	assert_eq!(refused.refusal.code, Some(FailureCode::InvitationEnded));
	// The minter leaving retires what it let in.
	let other = world
		.rooms
		.mint_invitation(&entrance.room, alice, MembershipKind::Participant)
		.unwrap();
	world.rooms.retire_membership(&entrance.room, alice);
	assert_eq!(
		world.rooms.claim_invitation(other, receipt).unwrap_err().reason(),
		"invitation-ended: this room invitation has ended"
	);
}

#[test]
fn a_full_room_of_invitations_lets_go_of_a_spent_one() {
	let mut world = World::new(false);
	let entrance = world.open(1, "Secret", RoomPolicy::Private);
	let alice = world.join(1, &entrance, "Alice").membership;
	let mint = |world: &mut World| {
		world
			.rooms
			.mint_invitation(&entrance.room, alice, MembershipKind::Participant)
	};
	let unused = mint(&mut world).unwrap();
	let spent = mint(&mut world).unwrap();
	let receipt = "0123456789abcdef0123456789abcdef";
	let claimed = world.rooms.claim_invitation(spent, receipt).unwrap();
	world.join(2, &claimed, "Bob");
	for _ in 2..MAX_ROOM_INVITATIONS {
		mint(&mut world).unwrap();
	}
	mint(&mut world).expect("the spent invitation makes room");
	assert!(mint(&mut world).is_err(), "every invitation held is unused");
	assert!(world.rooms.claim_invitation(unused, receipt).is_ok());
	assert!(world.rooms.claim_invitation(spent, receipt).is_err());
	// Bob keeps the seat, and joining again is still the same admission.
	assert!(world.rooms.gate_open(2, &claimed, &world.authority));
}

#[test]
fn a_spent_invitation_answers_only_the_seat_it_admitted() {
	let mut world = World::new(false);
	let entrance = world.open(1, "Secret", RoomPolicy::Private);
	let alice = world.join(1, &entrance, "Alice").membership;
	let invitation = world
		.rooms
		.mint_invitation(&entrance.room, alice, MembershipKind::Participant)
		.unwrap();
	let claimed = world
		.rooms
		.claim_invitation(invitation, "0123456789abcdef0123456789abcdef")
		.unwrap();
	let bob = world.join(2, &claimed, "Bob").membership;
	let join = |world: &mut World, connection: u32, nick: &str| {
		world
			.rooms
			.subscribe(
				connection,
				&claimed,
				nick,
				"i",
				None,
				"s",
				None,
				&mut world.directory,
				unproved,
				&world.authority,
				None,
			)
			.map(|seated| seated.membership)
			.map_err(|refused| refused.refusal.code)
	};
	// Bob's join again, as after an answer that never arrived, keeps one seat.
	let again = join(&mut world, 2, "Bob").unwrap();
	assert_ne!(again, bob);
	assert!(world.rooms.retire_membership(&entrance.room, bob).presence.is_empty());
	assert_eq!(world.rooms.rooms[&entrance.room].members.len(), 2);
	// Nobody else passes, whatever name they ask for.
	assert_eq!(join(&mut world, 3, "Bob"), Err(Some(FailureCode::InvitationEnded)));
	assert_eq!(join(&mut world, 3, "Carol"), Err(Some(FailureCode::InvitationEnded)));
	// Alice sits in the room by another entrance, which this one never admitted.
	assert_eq!(join(&mut world, 1, "Alice"), Err(Some(FailureCode::InvitationEnded)));
	// A seat that left gave its admission back to nobody.
	world.rooms.retire_membership(&entrance.room, again);
	assert_eq!(join(&mut world, 2, "Bob"), Err(Some(FailureCode::InvitationEnded)));
}
