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
	// The same receipt claims again after a lost answer, and one seat is
	// admitted.
	let again = world.rooms.claim_invitation(invitation, receipt).unwrap();
	let seated = world.join(2, &again, "Bob");
	assert_eq!(seated.kind, MembershipKind::Observer);
	let refused = world
		.rooms
		.subscribe(
			3,
			&claimed,
			"Carol",
			crate::room::join_token::JoinToken::new("join").unwrap(),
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
}

#[test]
fn an_invitation_ends_with_its_minter() {
	let mut world = World::new(false);
	let entrance = world.open(1, "Secret", RoomPolicy::Private);
	let alice = world.join(1, &entrance, "Alice").membership;
	let receipt = "0123456789abcdef0123456789abcdef";
	// The minter leaving retires what it let in.
	let other = world
		.rooms
		.mint_invitation(&entrance.room, alice, MembershipKind::Participant)
		.unwrap();
	world.rooms.leave(&entrance.room, alice).unwrap();
	assert_eq!(
		world.rooms.claim_invitation(other, receipt).unwrap_err().reason(),
		"invitation-ended: this room invitation has ended"
	);
}
