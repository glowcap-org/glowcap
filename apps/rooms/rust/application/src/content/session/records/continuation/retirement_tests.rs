use super::*;

fn field<K>(slot: u64) -> FieldKey<K> {
	FieldKey::new(NonZeroU64::new(slot).unwrap(), NonZeroU64::MIN)
}

fn peer(slot: u64) -> Peer {
	Peer {
		directory: field(slot),
		registration: Text::new("directory-registration".into()).unwrap(),
	}
}

fn route(slot: u64) -> Route {
	Route {
		access: field(1),
		inbox: field(slot),
	}
}

fn issue(custody: &mut Custody, key: Key, peer: Peer, route: Route, name: &str) {
	let current = Credential {
		generation: NonZeroU64::MIN,
		secret: Secret::new([1; 32]).unwrap(),
	};
	custody
		.insert_if_new(key, peer, route, Id::new(name.into()).unwrap(), current, 1)
		.unwrap();
}

#[test]
fn peer_retirement_removes_only_the_exact_turn_on_its_current_route() {
	let turn = [1; 32];
	let ask = Key::new(turn, [1; 33]);
	let other = Key::new([2; 32], [1; 33]);
	let mut custody = Custody::default();
	issue(&mut custody, ask.clone(), peer(1), route(1), "original");
	issue(&mut custody, other.clone(), peer(1), route(1), "original");
	assert_eq!(custody.retire_offer(&turn, &peer(2), route(1)), Ok(false));
	assert_eq!(custody.retire_offer(&turn, &peer(1), route(2)), Err(Refusal::Conflict));
	assert!(custody.retry(&ask, &peer(1), route(1), 1).is_ok());
	assert_eq!(custody.retire_offer(&turn, &peer(1), route(1)), Ok(true));
	assert_eq!(custody.retire_offer(&turn, &peer(1), route(1)), Ok(false));
	assert!(matches!(
		custody.retry(&ask, &peer(1), route(1), 1),
		Err(Refusal::Absent)
	));
	assert!(custody.retry(&other, &peer(1), route(1), 1).is_ok());
}

#[test]
fn peer_retirement_recognizes_a_move_still_staged_in_custody() {
	let turn = [1; 32];
	let ask = Key::new(turn, [1; 33]);
	let mut custody = Custody::default();
	issue(&mut custody, ask.clone(), peer(1), route(1), "original");
	let attempt = Attempt {
		ordinal: NonZeroU64::MIN,
		route: route(2),
		successor: Secret::new([2; 32]).unwrap(),
	};
	custody
		.stage(
			&ask,
			&peer(1),
			NonZeroU64::MIN,
			attempt.clone(),
			Id::new("replacement".into()).unwrap(),
		)
		.unwrap();
	assert_eq!(custody.retire_offer(&turn, &peer(1), route(3)), Err(Refusal::Conflict));
	assert_eq!(custody.retire_offer(&turn, &peer(1), route(2)), Ok(true));
	assert_eq!(
		custody.settle(&ask, &attempt, Outcome::CannotCommit(NonZeroU64::MIN)),
		Err(Refusal::Absent)
	);
}

#[test]
fn explicit_close_retires_a_staged_or_current_conversation_without_reaching_a_sibling() {
	let mut custody = Custody::default();
	let original = Key::new([1; 32], [1; 33]);
	let sibling = Key::new([2; 32], [1; 33]);
	let peer = peer(1);
	issue(&mut custody, original.clone(), peer.clone(), route(1), "original");
	issue(&mut custody, sibling.clone(), peer.clone(), route(3), "sibling");
	let attempt = Attempt {
		ordinal: NonZeroU64::MIN,
		route: route(2),
		successor: Secret::new([2; 32]).unwrap(),
	};
	let stage = |custody: &mut Custody| {
		custody
			.stage(
				&original,
				&peer,
				NonZeroU64::MIN,
				attempt.clone(),
				Id::new("replacement".into()).unwrap(),
			)
			.unwrap();
	};

	stage(&mut custody);
	custody.retire_conversation("replacement");
	assert!(custody.keys_for_peer(&[1; 33], &peer, 1).as_slice() == [sibling.clone()]);

	issue(&mut custody, original.clone(), peer.clone(), route(1), "original");
	stage(&mut custody);
	custody
		.settle(
			&original,
			&attempt,
			Outcome::Accepted {
				generation: NonZeroU64::new(2).unwrap(),
				watch: None,
			},
		)
		.unwrap();
	custody.retire_conversation("original");
	assert!(custody.retry(&original, &peer, route(2), 1).is_ok());
	custody.retire_conversation("replacement");
	assert!(custody.keys_for_peer(&[1; 33], &peer, 1).as_slice() == [sibling]);
}
