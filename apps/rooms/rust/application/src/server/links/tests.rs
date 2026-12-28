//! The authority read from a kept server document, its derivations pinned
//! to fixed vectors so a secret never re-derives to a different name, and
//! every change as a value.
use super::*;
use crate::server::document::Document;
use alloc::vec::Vec;
mod release;

/// A kept document for a server with one linked room, a steward, a
/// manager, and a managed room under it. The derivation vectors below are
/// fixed over this document.
const KEPT: &str = r#"{"version":1,"identitySeed":"0101010101010101010101010101010101010101010101010101010101010101","roomLinkSecret":"0202020202020202020202020202020202020202020202020202020202020202","linkedRooms":["Garden","~00000000000000000000000000000001"],"revokedRooms":["old"],"roomLinkGenerations":[{"name":"garden","generation":3}],"stewards":[{"name":"garden","generation":1,"issued":true}],"managers":[{"name":"~00000000000000000000000000000001","generation":2,"issued":false},{"name":"old","generation":1,"issued":true}],"managedRooms":[{"id":"~00000000000000000000000000000001","name":"Garden","generation":2,"policy":{"visibility":"listed","entry":"open","speaking":"moderated"}}],"subjects":[{"name":"garden","description":"seedlings","link":"ocapn://peer.tcp/s/c3dpc3M"},{"name":"~00000000000000000000000000000001","description":"kept"}]}"#;
const MANAGED: &str = "~00000000000000000000000000000001";

fn kept() -> Authority {
	Authority::read(&Document::decode(KEPT).unwrap()).unwrap()
}

/// A secret other than the kept document's, read out of that document.
fn other_secret() -> [u8; KEY_BYTES] {
	*kept().identity_seed()
}

fn described(description: &str) -> Subject {
	Subject::new(description.into(), None).unwrap()
}

/// The description `authority` remembers for `name`.
fn description<'a>(authority: &'a Authority, name: &str) -> Option<&'a str> {
	authority.subject(name).map(Subject::description)
}

#[test]
fn named_publication_survives_reopen_and_retires_with_its_exact_policy_generation() {
	let authority = kept().remembered(MANAGED, false, true, None).unwrap().unwrap();
	let entry = authority.named_publication("GARDEN").unwrap();
	let publication = entry.id.text().as_str().unwrap();
	assert_eq!(
		entry.offers,
		crate::fields::Nullable::Value(crate::room::policy::MembershipKind::Observer)
	);
	assert_eq!(authority.publication_room(publication).unwrap().id, MANAGED);
	let cold = Authority::read(&authority.document()).unwrap();
	assert_eq!(cold.named_publication("garden"), Some(entry.clone()));
	assert_ne!(
		publication,
		crate::directory::registration::Id::from_entropy(authority.room_entropy(MANAGED, 2)).as_str()
	);
	let rooms = crate::server::rooms::Rooms::<u8, u8>::new(None, crate::files::FileLimits::default());
	let entrance = rooms.enter_publication(publication, &cold).unwrap();
	assert_eq!(entrance.kind, crate::room::policy::MembershipKind::Observer);
	assert!(rooms.gate_open(1, &entrance, &cold));
	let changed = cold
		.with_managed_room_policy(MANAGED, "Garden", RoomPolicy::Open)
		.unwrap()
		.unwrap();
	assert!(changed.publication_room(publication).is_none());
	assert!(rooms.enter_publication(publication, &changed).is_err());
	assert!(!rooms.gate_open(1, &entrance, &changed));
	let secret = changed
		.with_managed_room_policy(MANAGED, "Secret Garden", RoomPolicy::Private)
		.unwrap()
		.unwrap();
	assert!(secret.named_publication("Secret Garden").is_none());
	assert!(secret.publication_room(publication).is_none());
}

#[test]
fn linked_publication_survives_dormancy_and_fences_revocation_reissue_and_reset() {
	let authority = kept();
	let entry = authority.named_publication("Garden").unwrap();
	// The independent ordinary durable name is not the managed display name.
	let authority = authority.remembered("Orchard", false, false, None).unwrap().unwrap();
	let ordinary = authority.named_publication("ORCHARD").unwrap();
	let id = ordinary.id.text().as_str().unwrap();
	let cold = Authority::read(&authority.document()).unwrap();
	assert_eq!(cold.named_publication("orchard"), Some(ordinary.clone()));
	assert!(!cold.publication_room(id).unwrap().managed);
	let rooms = crate::server::rooms::Rooms::<u8, u8>::new(None, crate::files::FileLimits::default());
	let entrance = rooms.enter_publication(id, &cold).unwrap();
	assert_eq!(entrance.kind, crate::room::policy::MembershipKind::Participant);
	assert!(rooms.gate_open(1, &entrance, &cold));
	let revoked = cold.with_room_link_revoked("Orchard").unwrap();
	assert!(revoked.named_publication("Orchard").is_none());
	assert!(rooms.enter_publication(id, &revoked).is_err());
	assert!(!rooms.gate_open(1, &entrance, &revoked));
	let reissued = revoked.remembered("Orchard", false, false, None).unwrap().unwrap();
	assert_ne!(reissued.named_publication("Orchard").unwrap().id, ordinary.id);
	assert!(rooms.enter_publication(id, &reissued).is_err());
	let reset = reissued.factory_reset(other_secret()).unwrap();
	assert!(reset.publications.is_empty());
	assert!(reset.named_publication("Orchard").is_none());
	assert!(reset.publication_room(entry.id.text().as_str().unwrap()).is_none());
}

#[test]
fn private_bearer_links_have_no_public_witness_and_managed_public_policy_is_independent() {
	let opaque = "~00000000000000000000000000000009";
	let authority = kept().remembered(opaque, false, false, None).unwrap().unwrap();
	assert!(authority.named_publication(opaque).is_none());
	assert!(authority.publications.values().all(|id| id != opaque));
	let entry = authority.named_publication("Garden").unwrap();
	let cleared = authority.with_subject(MANAGED, &Subject::default()).unwrap().unwrap();
	let revoked = cleared.with_room_link_revoked(MANAGED).unwrap();
	let cold = Authority::read(&revoked.document()).unwrap();
	assert!(!cold.room_link_active(MANAGED));
	assert_eq!(cold.named_publication("Garden"), Some(entry.clone()));
	assert!(
		cold.publication_room(entry.id.text().as_str().unwrap())
			.unwrap()
			.managed
	);
}

fn hex(bytes: &[u8]) -> String {
	crate::fields::lower_hex(bytes)
}

#[test]
fn the_kept_document_reads_and_writes_back_the_same_relations() {
	let authority = kept();
	assert_eq!(authority.linked_rooms().collect::<Vec<_>>(), ["Garden", MANAGED]);
	assert!(authority.room_link_active("garden"));
	assert_eq!(authority.room_link_generation("GARDEN"), 3);
	assert!(authority.room_link_generation_is_current("Garden", 3));
	assert!(!authority.room_link_generation_is_current("old", 0));
	assert!(authority.has_steward("Garden"));
	assert_eq!(authority.steward_generation("garden"), 1);
	assert!(!authority.has_manager(MANAGED));
	assert_eq!(authority.manager_generation(MANAGED), 2);
	assert!(authority.has_manager("old"));
	assert_eq!(authority.managed_room(MANAGED).unwrap().name, "Garden");
	assert_eq!(authority.managed_room_id_for_name("garden"), Some(MANAGED));
	assert_eq!(authority.managed_room(MANAGED).unwrap().generation, 2);
	assert_eq!(description(&authority, "Garden"), Some("seedlings"));
	assert_eq!(
		authority.subject("garden").and_then(Subject::link),
		Some("ocapn://peer.tcp/s/c3dpc3M")
	);
	assert_eq!(description(&authority, MANAGED), Some("kept"));
	assert_eq!(authority.subject(MANAGED).and_then(Subject::link), None);
	// The document written back holds the same relations; row order and the
	// casing a generation row remembers are the writer's, not the contract.
	let written = authority.document();
	assert_eq!(Authority::read(&written).unwrap(), authority);
	assert_eq!(
		Authority::read(&Document::decode(&written.encode().unwrap()).unwrap()).unwrap(),
		authority
	);
}

#[test]
fn derivations_match_the_typescript_owner() {
	let authority = kept();
	assert_eq!(
		hex(&authority.room_entropy("Garden", 3)),
		"401d42f644b5416e765153547ff1cc99"
	);
	assert_eq!(
		hex(&authority.room_entropy("Garden", 0)),
		"69a6defe9d4b6c06982cf08633e6a354"
	);
	assert_eq!(
		hex(&authority.room_entropy(MANAGED, 0)),
		"fa2a65a38c2475598cda13438d2af660"
	);
	assert_eq!(
		hex(&authority.steward_entropy("Garden", 1)),
		"6ec3559075cc70aa2e73a2c06620a686"
	);
	assert_eq!(
		hex(&authority.steward_entropy("Garden", 0)),
		"1a4f7ba21cf7c86898857d4bcc4b6d4a"
	);
	assert_eq!(
		hex(&authority.steward_entropy("old", 0)),
		"f31215cd40a877e249545686f4bb6950"
	);
	assert_eq!(
		hex(&authority.manager_entropy(MANAGED, 2)),
		"ee7a888664843beeb4155f498f13182e"
	);
	assert_eq!(
		hex(&authority.manager_entropy("old", 1)),
		"bff98fb2dd63a34474d21bea83b7e173"
	);
	assert_eq!(authority.manager_identity("Garden"), "4ad15b7a15e95c4552983881f3146993");
	assert_eq!(authority.manager_identity(MANAGED), "370e11f508b513a822aa4a34bf965791");
	assert_eq!(
		crate::room::authority::room_identity("abc").unwrap(),
		"f973c89fd448e068d6cbeb9cf64da077e622dce8fd983733725aa2f56c7cbfd4"
	);
}

#[test]
fn remembering_links_a_name_once_and_revives_a_revoked_one_under_a_new_generation() {
	let authority = kept();
	assert_eq!(authority.remembered("garden", false, false, None).unwrap(), None);
	let next = authority.remembered("Orchard", false, false, None).unwrap().unwrap();
	assert!(next.room_link_active("orchard"));
	assert_eq!(next.room_link_generation("Orchard"), 0);
	assert_eq!(next.document().linked_rooms.as_slice().len(), 3);
	assert_eq!(next.remembered("Orchard", false, false, None).unwrap(), None);
	// A revoked name comes back under the next generation.
	let revived = next.remembered("old", false, false, None).unwrap().unwrap();
	assert!(revived.room_link_active("old"));
	assert_eq!(revived.room_link_generation("old"), 1);
	assert!(revived.document().revoked_rooms.as_slice().is_empty());
	assert_ne!(revived.room_entropy("old", 1), authority.room_entropy("old", 0));
}

#[test]
fn stewards_and_managers_issue_by_generation_and_revoke_to_the_next() {
	let authority = kept();
	let (revoked, generation) = authority.with_steward_revoked("Garden").unwrap();
	assert_eq!(generation, 2);
	assert!(!revoked.has_steward("garden"));
	assert!(
		revoked
			.stewardship("garden")
			.is_some_and(|row| row.generation == 2 && !row.issued)
	);
	assert_eq!(
		revoked.with_steward_revoked("Garden").unwrap_err().code,
		Some(FailureCode::NotSteward)
	);
	let reissued = revoked.remembered("Garden", true, false, None).unwrap().unwrap();
	assert!(reissued.steward_generation_is_current("Garden", 3));
	assert_ne!(
		reissued.steward_entropy("Garden", 3),
		authority.steward_entropy("Garden", 1)
	);
	let (managers, generation) = authority.with_manager_revoked("old").unwrap();
	assert_eq!(generation, 2);
	assert!(!managers.has_manager("old"));
	assert_eq!(managers.with_manager_revoked("old").unwrap_err().code, None);
	let reissued = managers.remembered(MANAGED, false, true, None).unwrap().unwrap();
	assert!(reissued.manager_generation_is_current(MANAGED, 3));
}

#[test]
fn a_managed_room_is_filed_under_its_opaque_id_and_repolicied_by_generation() {
	let authority = kept();
	let id = "~00000000000000000000000000000002";
	let refused = authority
		.remembered(
			"Plain",
			false,
			true,
			Some(Registration {
				name: "Plain",
				policy: RoomPolicy::Open,
			}),
		)
		.unwrap_err();
	assert_eq!(refused.reason(), "managed room state needs opaque room identity");
	let next = authority
		.remembered(
			id,
			false,
			true,
			Some(Registration {
				name: "Yard",
				policy: RoomPolicy::Private,
			}),
		)
		.unwrap()
		.unwrap();
	assert!(next.has_manager(id));
	assert_eq!(next.managed_room(id).unwrap().generation, 1);
	assert_eq!(
		next.managed_room_id_for_name("Yard"),
		None,
		"a private room is not named"
	);
	let listed = next
		.with_managed_room_policy(id, "Yard", RoomPolicy::Open)
		.unwrap()
		.unwrap();
	assert_eq!(listed.managed_room_id_for_name("yard"), Some(id));
	assert_eq!(listed.managed_room(id).unwrap().generation, 2);
	assert_eq!(
		listed.with_managed_room_policy(id, "Yard", RoomPolicy::Open).unwrap(),
		None
	);
	// A different registration cannot overwrite a filed managed room.
	let refused = listed
		.remembered(
			id,
			false,
			false,
			Some(Registration {
				name: "Other",
				policy: RoomPolicy::Open,
			}),
		)
		.unwrap_err();
	assert_eq!(
		refused.reason(),
		"managed room creation does not replace existing room state"
	);
	Authority::read(&listed.document()).unwrap();
}

#[test]
fn subjects_follow_durable_names_and_a_link_revocation() {
	let authority = kept();
	let held = authority.subject("Garden").unwrap().clone();
	assert_eq!(authority.with_subject("Garden", &held).unwrap(), None);
	// The same description without the link is a different subject.
	let unlinked = authority
		.with_subject("Garden", &described("seedlings"))
		.unwrap()
		.unwrap();
	assert_eq!(unlinked.subject("garden"), Some(&described("seedlings")));
	let changed = authority
		.with_subject("garden", &described("sprouts"))
		.unwrap()
		.unwrap();
	assert_eq!(description(&changed, "Garden"), Some("sprouts"));
	let cleared = changed.with_subject("Garden", &Subject::default()).unwrap().unwrap();
	assert_eq!(cleared.subject("Garden"), None);
	assert_eq!(cleared.with_subject("Garden", &Subject::default()).unwrap(), None);
	// An unlinked managed id keeps no subject; an unlinked public name does.
	assert_eq!(
		cleared
			.with_subject("~00000000000000000000000000000009", &described("x"))
			.unwrap(),
		None
	);
	let board = Subject::new("the board".into(), Some("ocapn://host.tcp/s/Ym9hcmQ".into())).unwrap();
	let public = cleared.with_subject("Meadow", &board).unwrap().unwrap();
	assert_eq!(
		Authority::read(&public.document()).unwrap().subject("meadow"),
		Some(&board)
	);
	// A managed room still filed under its manager cannot lose its link: the
	// document's relations refuse it before the change is written.
	let refused = authority.with_room_link_revoked(MANAGED).unwrap_err();
	assert!(
		refused.reason().starts_with("rooms state change is invalid"),
		"{refused}"
	);
	// A public room's link goes with its steward; its subject stays.
	let revoked = authority.with_room_link_revoked("Garden").unwrap();
	assert!(!revoked.room_link_active("garden"));
	assert!(!revoked.has_steward("Garden"));
	assert_eq!(description(&revoked, "Garden"), Some("seedlings"));
	// With nothing left standing on the name, its place in the registry is free.
	assert_eq!(revoked.document().revoked_rooms.as_slice().len(), 1);
	assert_eq!(
		revoked.with_room_link_revoked("nowhere").unwrap_err().code,
		Some(FailureCode::NoSuchRoom)
	);
	Authority::read(&revoked.document()).unwrap();
}

#[test]
fn a_factory_reset_keeps_identity_and_public_subjects_only() {
	let authority = kept();
	let reset = authority.factory_reset(other_secret()).unwrap();
	assert_eq!(reset.identity_seed(), authority.identity_seed());
	assert_eq!(reset.linked_rooms().count(), 0);
	assert!(!reset.has_steward("Garden"));
	assert_eq!(description(&reset, "Garden"), Some("seedlings"));
	assert_eq!(reset.subject(MANAGED), None);
	assert_ne!(reset.room_entropy("Garden", 0), authority.room_entropy("Garden", 0));
	Authority::read(&reset.document()).unwrap();
}

/// A capability holds its generation as a number, and one issued before a
/// factory reset outlives it in any session the reset left connected.
#[test]
fn nothing_issued_before_a_factory_reset_is_current_after_one() {
	const SECOND: &str = "~00000000000000000000000000000002";
	let orchard = || {
		Some(Registration {
			name: "Orchard",
			policy: RoomPolicy::Open,
		})
	};
	// A link with no generation row, and a manager and a managed room at
	// their first generations, beside the kept steward at its first.
	let before = kept().remembered("plain", false, false, None).unwrap().unwrap();
	let before = before.remembered(SECOND, false, true, orchard()).unwrap().unwrap();
	let held = |authority: &Authority| {
		[
			authority.room_link_generation_is_current("plain", before.room_link_generation("plain")),
			authority.room_link_generation_is_current("garden", before.room_link_generation("garden")),
			authority.steward_generation_is_current("garden", before.steward_generation("garden")),
			authority.manager_generation_is_current(SECOND, before.manager_generation(SECOND)),
			authority.managed_room(SECOND).map(|room| room.generation)
				== before.managed_room(SECOND).map(|room| room.generation),
		]
	};
	assert_eq!(held(&before), [true; 5]);
	// The same names are linked, stewarded, managed, and registered again.
	let after = before.factory_reset(other_secret()).unwrap();
	let after = after.remembered("plain", false, false, None).unwrap().unwrap();
	let after = after.remembered("garden", true, false, None).unwrap().unwrap();
	let after = after.remembered(SECOND, false, true, orchard()).unwrap().unwrap();
	assert!(after.has_steward("garden") && after.has_manager(SECOND));
	assert_eq!(held(&after), [false; 5]);
	// The stored document carries the floor, so a restart derives the same
	// links, and a second reset moves the numbering again.
	let stored = after.document().encode().unwrap();
	assert!(stored.contains("\"generationFloor\":"), "{stored}");
	let cold = Authority::read(&Document::decode(&stored).unwrap()).unwrap();
	let plain = after.room_link_generation("plain");
	assert_eq!(cold.room_link_generation("plain"), plain);
	assert_eq!(cold.room_entropy("plain", plain), after.room_entropy("plain", plain));
	let steward = after.steward_generation("garden");
	assert_eq!(
		cold.steward_entropy("garden", steward),
		after.steward_entropy("garden", steward)
	);
	let again = cold.factory_reset(other_secret()).unwrap();
	let again = again.remembered("plain", false, false, None).unwrap().unwrap();
	assert!(!again.room_link_generation_is_current("plain", after.room_link_generation("plain")));
}

#[test]
fn a_factory_reset_with_no_generation_left_above_is_refused() {
	let last = KEPT.replace(
		r#"{"name":"garden","generation":3}"#,
		r#"{"name":"garden","generation":9007199254740991}"#,
	);
	assert_ne!(last, KEPT);
	let authority = Authority::read(&Document::decode(&last).unwrap()).unwrap();
	let refused = authority.factory_reset(other_secret()).unwrap_err();
	assert_eq!(refused.reason(), "this server has exhausted its generations");
	// A floor at the last generation leaves a managed room none to take.
	let mut document = kept().factory_reset(other_secret()).unwrap().document();
	document.generation_floor = SafeInteger::new(MAX_SAFE);
	let refused = Authority::read(&document)
		.unwrap()
		.remembered(
			MANAGED,
			false,
			false,
			Some(Registration {
				name: "Garden",
				policy: RoomPolicy::Open,
			}),
		)
		.unwrap_err();
	assert_eq!(
		refused.reason(),
		"room \"Garden\" exhausted public entrance generations"
	);
}

#[test]
fn the_link_registry_is_bounded() {
	let mut full = Document::fresh([1; KEY_BYTES], [2; KEY_BYTES]);
	full.linked_rooms = List(
		(0..document::MAX_ROOM_LINKS - 1)
			.map(|n| durable(&format!("r{n}")))
			.collect(),
	);
	full.revoked_rooms = List(alloc::vec![durable("gone")]);
	let authority = Authority::read(&full).unwrap();
	let refused = authority.remembered("one-more", false, false, None).unwrap_err();
	assert_eq!(refused.code, Some(FailureCode::RoomLinksFull));
	assert!(authority.remembered("r1", false, false, None).unwrap().is_none());
	// A revoked name comes back without spending a row.
	assert!(authority.remembered("gone", false, false, None).unwrap().is_some());
}

/// Entropy is derived from a label with no escaping, so a room name that
/// carries control characters spells another authority's label. A server
/// that took such a name would publish two durable names under one token,
/// which is why a room name never carries them.
#[test]
fn a_name_spelling_a_steward_or_manager_label_derives_that_authoritys_entropy() {
	let authority = kept();
	assert_eq!(
		authority.room_entropy("steward\0vault", 0),
		authority.steward_entropy("vault", 0)
	);
	assert_eq!(
		authority.room_entropy("manager\u{0}0\u{0}vault", 0),
		authority.manager_entropy("vault", 0)
	);
	assert_ne!(
		authority.room_entropy("vault", 0),
		authority.steward_entropy("vault", 0)
	);
}

#[test]
fn a_durable_name_with_control_characters_is_never_remembered() {
	let authority = kept();
	for name in ["steward\0vault", "manager\u{0}0\u{0}vault", "bell\u{7}", "flip\u{202e}"] {
		let refused = authority.remembered(name, false, false, None).unwrap_err();
		assert!(
			refused.reason().contains("control or text-direction"),
			"{name:?}: {}",
			refused.reason()
		);
	}
}

#[test]
fn a_managed_room_takes_no_public_name_with_control_characters() {
	let authority = kept().remembered(MANAGED, false, true, None).unwrap().unwrap();
	let renamed = authority
		.with_managed_room_policy(MANAGED, "bell\u{7}", RoomPolicy::Open)
		.unwrap_err();
	assert!(
		renamed.reason().contains("control or text-direction"),
		"{}",
		renamed.reason()
	);
	// An id the kept document holds no record under, so the name is new.
	let registered = authority
		.remembered(
			"~00000000000000000000000000000002",
			false,
			true,
			Some(Registration {
				name: "flip\u{202e}",
				policy: RoomPolicy::Open,
			}),
		)
		.unwrap_err();
	assert!(
		registered.reason().contains("control or text-direction"),
		"{}",
		registered.reason()
	);
}

#[test]
fn a_stored_document_with_a_control_name_does_not_load() {
	for (held, with) in [
		(
			r#""linkedRooms":["Garden","#,
			r#""linkedRooms":["bell\u0007","Garden","#,
		),
		(
			r#""revokedRooms":["old"]"#,
			r#""revokedRooms":["old","steward\u0000vault"]"#,
		),
		(
			r#""name":"Garden","generation":2"#,
			r#""name":"bell\u0007","generation":2"#,
		),
		(
			r#"{"name":"garden","description""#,
			r#"{"name":"flip\u202e","description":"x"},{"name":"garden","description""#,
		),
	] {
		assert_eq!(KEPT.matches(held).count(), 1, "{held}");
		assert_eq!(
			Document::decode(&KEPT.replace(held, with)).err(),
			Some(crate::server::document::Error::Name),
			"{with}"
		);
	}
}

#[test]
fn forgetting_a_described_managed_room_validates_only_the_whole_successor() {
	let authority = kept();
	assert!(authority.subject(MANAGED).is_some());
	// Taking down only the link would leave the managed room's subject with
	// no linked name, which no document allows.
	assert!(authority.with_room_link_revoked(MANAGED).is_err());
	let forgotten = authority.with_room_forgotten(MANAGED).unwrap().unwrap();
	let cold = Authority::read(&forgotten.document()).unwrap();
	assert!(!cold.room_link_active(MANAGED));
	assert_eq!(cold.subject(MANAGED), None);
	// The public room named Garden answers its name again.
	assert_ne!(cold.named_publication("Garden"), authority.named_publication("Garden"));
	assert_eq!(cold.subject("Garden"), authority.subject("Garden"));
}
