//! A name leaves the bounded registry when nothing stands on it, and no link
//! minted for it afterward repeats one minted before.
use super::*;

/// A kept document for a server that holds nothing yet.
const BARE: &str = r#"{"version":1,"identitySeed":"0101010101010101010101010101010101010101010101010101010101010101","roomLinkSecret":"0202020202020202020202020202020202020202020202020202020202020202","linkedRooms":[],"revokedRooms":[],"roomLinkGenerations":[],"stewards":[],"managers":[],"managedRooms":[],"subjects":[]}"#;

fn full() -> Authority {
	let mut full = Document::decode(BARE).unwrap();
	full.linked_rooms = List(
		(0..document::MAX_ROOM_LINKS)
			.map(|n| durable(&format!("r{n}")))
			.collect(),
	);
	Authority::read(&full).unwrap()
}

fn cold(authority: &Authority) -> Authority {
	let read = Authority::read(&authority.document()).unwrap();
	assert_eq!(&read, authority, "the stored document holds the whole authority");
	read
}

#[test]
fn a_revoked_or_forgotten_name_frees_its_place_in_a_full_registry() {
	let full = full();
	let refused = full.remembered("one-more", false, false, None).unwrap_err();
	assert_eq!(refused.code, Some(FailureCode::RoomLinksFull));
	let revoked = cold(&full.with_room_link_revoked("r1").unwrap());
	assert!(revoked.document().revoked_rooms.as_slice().is_empty());
	let taken = revoked.remembered("one-more", false, false, None).unwrap().unwrap();
	let forgotten = cold(&taken.with_room_forgotten("r2").unwrap().unwrap());
	assert!(forgotten.remembered("another", false, false, None).unwrap().is_some());
}

#[test]
fn a_released_name_never_mints_an_earlier_link_again() {
	let first = kept().remembered("Orchard", true, true, None).unwrap().unwrap();
	let room = first.room_link_generation("Orchard");
	let manager = first.manager_generation("Orchard");
	let steward = first.steward_generation("Orchard");
	let minted = (
		first.room_entropy("Orchard", room),
		first.manager_entropy("Orchard", manager),
		first.steward_entropy("Orchard", steward),
	);
	let forgotten = cold(&first.with_room_forgotten("Orchard").unwrap().unwrap());
	assert_eq!(forgotten.owned_name("Orchard"), None);
	let again = cold(&forgotten.remembered("orchard", true, true, None).unwrap().unwrap());
	assert!(again.room_link_generation("Orchard") > room);
	assert!(again.manager_generation("Orchard") > manager);
	let minted_again = (
		again.room_entropy("Orchard", again.room_link_generation("Orchard")),
		again.manager_entropy("Orchard", again.manager_generation("Orchard")),
		again.steward_entropy("Orchard", again.steward_generation("Orchard")),
	);
	assert_ne!(minted_again.0, minted.0);
	assert_ne!(minted_again.1, minted.1);
	assert_ne!(minted_again.2, minted.2);
	// A name remembered for the first time after a release starts above it too.
	let other = again.remembered("Meadow", false, false, None).unwrap().unwrap();
	assert!(other.room_link_generation("Meadow") > room);
	// A link that stood through the release keeps its generation.
	assert_eq!(again.room_link_generation("Garden"), 3);
}

#[test]
fn a_name_keeps_its_place_while_a_manager_or_a_room_key_stands_on_it() {
	// "old" has a revoked link and an issued manager.
	let authority = kept();
	assert!(authority.room_link_revoked("old"));
	let (bare, _) = authority.with_manager_revoked("old").unwrap();
	assert!(!cold(&bare).room_link_revoked("old"));
	let reissued = bare.remembered("old", false, true, None).unwrap().unwrap();
	assert!(reissued.manager_generation("old") > 2);
	// The holder of a room key makes the next link, so its revoked link stays.
	let key = "~00000000000000000000000000000009";
	let keyed = authority.remembered(key, false, false, None).unwrap().unwrap();
	let down = cold(&keyed.with_room_link_revoked(key).unwrap());
	assert!(down.room_link_revoked(key));
	assert!(!cold(&down.with_room_forgotten(key).unwrap().unwrap()).room_link_revoked(key));
}

#[test]
fn a_factory_reset_starts_above_every_released_generation() {
	let released = kept().with_room_forgotten("Garden").unwrap().unwrap();
	let fresh = released.document().fresh_generation.unwrap().get();
	assert_eq!(fresh, 4);
	let reset = cold(&released.factory_reset(other_secret()).unwrap());
	assert_eq!(reset.document().fresh_generation, None);
	assert!(reset.document().generation_floor.unwrap().get() > fresh);
	// A stored fresh generation at or below the floor is no document.
	let mut broken = reset.document();
	broken.fresh_generation = broken.generation_floor;
	assert!(Authority::read(&broken).is_err());
}
