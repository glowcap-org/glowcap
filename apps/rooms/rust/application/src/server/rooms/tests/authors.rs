//! Who a seat's author is. A turn belongs to the author that asked it, so
//! the author decides who may answer or stop it after the asker's seat changes.
use super::*;
use crate::room::author::Author;

/// The durable identity each connection here proved.
fn proved(connection: u32) -> Option<&'static str> {
	match connection {
		1 | 2 | 3 | 7 | 8 => Some("asker's peer"),
		4 => Some("another peer"),
		_ => None,
	}
}

/// Seat `connection` as `nick`.
fn seat(world: &mut World, connection: u32, entrance: &Entrance, nick: &str) -> (Author, MembershipKey) {
	let seated = world
		.rooms
		.subscribe(
			connection,
			entrance,
			nick,
			crate::room::join_token::JoinToken::new("join").unwrap(),
			"inbox",
			None,
			"seat",
			None,
			&mut world.directory,
			proved,
			&world.authority,
			None,
		)
		.unwrap_or_else(|refused| panic!("{}", refused.refusal));
	let author = world
		.rooms
		.membership_author(&entrance.room, seated.membership)
		.unwrap();
	(author, seated.membership)
}

#[test]
fn a_proved_peer_keeps_its_author_through_a_new_seat_and_nobody_else_takes_it() {
	let mut world = World::new(false);
	let garden = world.open(9, "Garden", RoomPolicy::Open);
	// A room closes when it empties, so one member stays throughout.
	world.join(9, &garden, "Keeper");
	let (asked, first) = seat(&mut world, 1, &garden, "Asker");

	// A reconnect ahead of the old connection's end: the new seat replaces
	// the old one, so one seat holds the author.
	assert_eq!(seat(&mut world, 2, &garden, "asker").0, asked);
	assert!(world.rooms.membership_author(&garden.room, first).is_err());

	// A reload: the old connection ends, and the same peer takes a new seat.
	world.rooms.connection_closed(2);
	assert_eq!(seat(&mut world, 3, &garden, "Asker").0, asked);

	// The nickname alone carries nothing to another peer or to no peer.
	world.rooms.connection_closed(3);
	let other = seat(&mut world, 4, &garden, "Asker").0;
	assert_ne!(other, asked);
	world.rooms.connection_closed(4);
	let unproved = seat(&mut world, 5, &garden, "Asker").0;
	assert!(unproved != asked && unproved != other);
	world.rooms.connection_closed(5);
	let again = seat(&mut world, 6, &garden, "Asker").0;
	assert!(again != unproved && again != asked);

	// The same peer is another author under another name and in another room.
	assert_ne!(seat(&mut world, 7, &garden, "Bystander").0, asked);
	let orchard = world.open(8, "Orchard", RoomPolicy::Open);
	assert_ne!(seat(&mut world, 8, &orchard, "Asker").0, asked);
}

#[test]
fn a_same_spelling_unproved_replacement_announces_the_original_author_left() {
	use crate::server::rooms::author_presence::Presence;
	let mut world = World::new(false);
	let garden = world.open(9, "Garden", RoomPolicy::Open);
	let (_, keeper) = seat(&mut world, 9, &garden, "Keeper");
	let (original, _) = seat(&mut world, 5, &garden, "Asker");
	let replacement = world
		.rooms
		.subscribe(
			5,
			&garden,
			"Asker",
			crate::room::join_token::JoinToken::new("join").unwrap(),
			"inbox",
			None,
			"seat",
			None,
			&mut world.directory,
			proved,
			&world.authority,
			None,
		)
		.unwrap_or_else(|refused| panic!("{}", refused.refusal));
	assert!(
		replacement
			.effects
			.tells
			.iter()
			.any(|tell| { tell.connection == 9 && matches!(tell.notice, Notice::AuthorPresenceChanged) })
	);
	assert!(matches!(
		world.rooms.author_presence(&garden.room, keeper, original).unwrap(),
		Presence::Offline(_)
	));
}
