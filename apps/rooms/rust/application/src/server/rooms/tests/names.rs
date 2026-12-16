//! What a room may be named. One function answers every verb that takes a
//! new name, so its refusals are the ones a person reads.
use super::*;

#[test]
fn room_faces_resolve_a_listed_name_or_an_exact_room_key() {
	let mut world = World::new(false);
	let listed = world.open(1, "Garden", RoomPolicy::Open);
	let private = world.open(2, "Hideout", RoomPolicy::Private);
	let private_key = private.room.as_str().to_ascii_uppercase();
	for (name, key) in [
		("garden", &listed.room),
		("#GARDEN", &listed.room),
		(&private_key, &private.room),
	] {
		assert_eq!(world.rooms.face(name).unwrap().key, key);
	}
	assert!(world.rooms.face("Hideout").is_none());
	assert_eq!(world.rooms.faces().count(), 2);
}

#[test]
fn a_room_name_is_refused_empty_too_long_or_with_hidden_characters() {
	let reason = |name: &str| room_name_refusal(name).map(|refusal| refusal.reason());
	assert_eq!(reason("Salon"), None);
	assert_eq!(reason(""), Some("a room name may not be empty".into()));
	assert_eq!(reason(&"a".repeat(MAX_ROOM)), None);
	assert_eq!(
		reason(&"a".repeat(MAX_ROOM + 1)),
		Some(format!(
			"room-too-long: a room name may be at most {MAX_ROOM} characters"
		))
	);
	// Length counts UTF-16 units, as the page's own count does.
	assert_eq!(reason(&"\u{1f331}".repeat(MAX_ROOM / 2)), None);
	assert!(reason(&"\u{1f331}".repeat(MAX_ROOM / 2 + 1)).is_some());
	for hidden in ["bell\u{7}room", "flipped\u{202e}name", "arabic\u{61c}mark"] {
		assert_eq!(
			reason(hidden),
			Some("a room name may not contain control or text-direction characters".into()),
			"{hidden:?}"
		);
	}
}

#[test]
fn a_name_that_is_not_allowed_is_not_called_too_long() {
	let mut world = World::new(false);
	let entrance = world.open(1, "Garden", RoomPolicy::Open);
	let refused = world
		.rooms
		.subscribe(
			1,
			&entrance,
			"everyone",
			crate::room::join_token::JoinToken::new("join").unwrap(),
			"inbox",
			None,
			"seat",
			None,
			&mut world.directory,
			|_| None,
			&world.authority,
			None,
		)
		.unwrap_err();
	assert_eq!(
		refused.refusal.reason(),
		"nick-not-allowed: the name \"everyone\" addresses everyone in a room"
	);
}
