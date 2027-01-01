//! One private data family retains sender and bridge origins beyond receipts,
//! and a bounded set of direct turn continuations. Workspace exports omit it.
use super::{Custody, Error, References, continuation, pages};
use crate::{content::session, fields::List};
use alloc::vec::Vec;
use serde::{Deserialize, Serialize};

pub type Origins = List<session::outgoing::Origin, { session::custody::MAX_FIELDS_PER_ROLE }>;
pub(crate) type Bridges = List<session::bridge::Witness, { session::bridge::MAX_WITNESSES }>;
/// Both empty arrays and their member names when the private family is first
/// allocated. Reservation proofs hold this envelope against the serde encoder.
pub const EMPTY_BYTES: usize = b"{\"outgoing\":[],\"bridges\":[]}".len();

#[derive(Serialize)]
struct Borrowed<'a> {
	outgoing: &'a Origins,
	bridges: &'a Bridges,
	#[serde(
		with = "continuation::codec",
		skip_serializing_if = "continuation::Custody::is_empty"
	)]
	continuations: &'a continuation::Custody,
}
#[derive(Deserialize, Default)]
#[serde(deny_unknown_fields)]
pub struct Private {
	pub outgoing: Origins,
	pub bridges: Bridges,
	#[serde(default, with = "continuation::codec")]
	pub continuations: continuation::Custody,
}
pub fn encode(
	outgoing: &Origins,
	bridges: &Bridges,
	continuations: &continuation::Custody,
) -> Result<Vec<Vec<u8>>, Error> {
	if outgoing.is_empty() && bridges.is_empty() && continuations.is_empty() {
		return Ok(Vec::new());
	}
	pages::encode(
		super::PROVENANCE.id,
		&serde_json::to_vec(&Borrowed {
			outgoing,
			bridges,
			continuations,
		})?,
	)
}
pub fn decode(payloads: &[&[u8]]) -> Result<Private, Error> {
	if payloads.is_empty() {
		return Ok(Private::default());
	}
	let bytes = pages::decode(super::PROVENANCE.id, payloads)?;
	Ok(serde_json::from_slice(&bytes)?)
}
pub fn check_bridges<R: References>(bridges: &Bridges, held: &Custody<R>) -> Result<(), Error> {
	for (at, witness) in bridges.as_slice().iter().enumerate() {
		if !witness.validate(held)
			|| bridges.as_slice()[..at]
				.iter()
				.any(|other| other.id == witness.id || other.operation == witness.operation)
		{
			return Err(Error::Fields);
		}
	}
	Ok(())
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::content::session::{custody::FieldKey, workspace};
	use continuation::{Attempt, Credential, Key, Next, Outcome, Peer, Refusal, Route, Secret};
	use core::num::NonZeroU64;

	fn number(value: u64) -> NonZeroU64 {
		NonZeroU64::new(value).unwrap()
	}

	fn peer(directory: u64) -> Peer {
		Peer {
			directory: FieldKey::new(number(directory), number(1)),
			registration: serde_json::from_str(r#""registered-peer""#).unwrap(),
		}
	}

	fn route(generation: u64) -> Route {
		Route {
			access: FieldKey::new(number(1), number(generation)),
			inbox: FieldKey::new(number(2), number(generation)),
		}
	}

	fn attempt(route: Route, value: u8) -> Attempt {
		Attempt {
			route,
			ordinal: number(1),
			successor: Secret::new([value; 32]).unwrap(),
		}
	}

	fn reopened(custody: &continuation::Custody) -> continuation::Custody {
		let pages = encode(&Origins::default(), &Bridges::default(), custody).unwrap();
		let payloads = pages.iter().map(Vec::as_slice).collect::<Vec<_>>();
		decode(&payloads).unwrap().continuations
	}

	fn initial() -> (Key, continuation::Custody) {
		let key = Key::new([3; 32], [4; 33]);
		let mut custody = continuation::Custody::default();
		custody
			.insert_if_new(
				key.clone(),
				peer(3),
				route(10),
				workspace::Id::new("original-dm".into()).unwrap(),
				Credential {
					generation: number(1),
					secret: Secret::new([5; 32]).unwrap(),
				},
				0,
			)
			.unwrap();
		(key, custody)
	}

	fn reopened_dm() -> workspace::Id {
		workspace::Id::new("reopened-dm".into()).unwrap()
	}

	#[test]
	fn initial_private_family_reserves_its_complete_encoded_envelope() {
		let outgoing = Origins::default();
		let bridges = Bridges::default();
		let continuations = continuation::Custody::default();
		assert_eq!(
			serde_json::to_vec(&Borrowed {
				outgoing: &outgoing,
				bridges: &bridges,
				continuations: &continuations,
			})
			.unwrap()
			.len(),
			EMPTY_BYTES
		);
	}

	#[test]
	fn a_lost_reply_keeps_both_credentials_through_reload_and_rotates_after_verification() {
		let (key, mut custody) = initial();
		let first = attempt(route(1), 6);
		let second = attempt(route(2), 7);
		assert!(matches!(
			custody.retry(&key, &peer(3), route(10), 0).unwrap().next,
			Next::Current
		));
		custody
			.stage(&key, &peer(3), number(1), first.clone(), reopened_dm())
			.unwrap();
		custody
			.stage(&key, &peer(3), number(1), first.clone(), reopened_dm())
			.unwrap();
		let mut custody = reopened(&custody);
		assert!(custody.keys_for_peer(&[4; 33], &peer(3), 0).as_slice() == [key.clone()]);
		assert!(custody.keys_for_peer(&[7; 33], &peer(3), 0).is_empty());

		let same_inbox = custody.retry(&key, &peer(3), route(1), 0).unwrap();
		assert!(matches!(same_inbox.next, Next::Resend(exact) if exact == first));
		let new_inbox = custody.retry(&key, &peer(3), route(2), 0).unwrap();
		assert_eq!(new_inbox.current.secret.bytes(), &[5; 32]);
		assert!(matches!(new_inbox.next, Next::Verify(exact) if exact == first));
		assert_eq!(
			custody.stage(&key, &peer(3), number(1), second.clone(), reopened_dm()),
			Err(Refusal::Conflict)
		);
		assert_eq!(
			custody.settle(
				&key,
				&second,
				Outcome::Accepted {
					generation: number(2),
					watch: None
				}
			),
			Err(Refusal::Conflict),
		);
		assert_eq!(
			custody.settle(
				&key,
				&first,
				Outcome::Accepted {
					generation: number(3),
					watch: None
				}
			),
			Err(Refusal::Conflict),
		);
		custody
			.settle(
				&key,
				&first,
				Outcome::Accepted {
					generation: number(2),
					watch: None,
				},
			)
			.unwrap();
		let mut custody = reopened(&custody);
		assert_eq!(
			custody.settle(
				&key,
				&first,
				Outcome::Accepted {
					generation: number(2),
					watch: None
				}
			),
			Ok(false)
		);
		assert!(matches!(
			custody.retry(&key, &peer(3), route(1), 0).unwrap().next,
			Next::Current
		));
		custody
			.stage(&key, &peer(3), number(2), second.clone(), reopened_dm())
			.unwrap();

		assert_eq!(
			custody.settle(&key, &first, Outcome::CannotCommit(number(1))),
			Err(Refusal::Conflict),
		);
		let after = custody.retry(&key, &peer(3), route(3), 0).unwrap();
		assert_eq!(after.current.generation, number(2));
		assert_eq!(after.current.secret.bytes(), &[6; 32]);
		assert!(matches!(after.next, Next::Verify(exact) if exact == second));
	}

	#[test]
	fn a_fenced_attempt_leaves_the_original_credential_in_its_own_grant() {
		let (key, mut custody) = initial();
		let first = attempt(route(1), 6);
		let stranger = Key::new([3; 32], [7; 33]);
		custody
			.stage(&key, &peer(3), number(1), first.clone(), reopened_dm())
			.unwrap();
		assert!(matches!(
			custody.retry(&stranger, &peer(3), route(1), 0),
			Err(Refusal::Absent)
		));
		assert_eq!(
			custody.settle(
				&stranger,
				&first,
				Outcome::Accepted {
					generation: number(2),
					watch: None
				}
			),
			Err(Refusal::Absent),
		);
		custody.settle(&key, &first, Outcome::CannotCommit(number(1))).unwrap();
		let mut custody = reopened(&custody);
		assert_eq!(
			custody.settle(&key, &first, Outcome::CannotCommit(number(1))),
			Ok(false)
		);
		let retry = custody.retry(&key, &peer(3), route(2), 0).unwrap();
		assert_eq!(retry.current.generation, number(1));
		assert_eq!(retry.current.secret.bytes(), &[5; 32]);
		assert!(matches!(retry.next, Next::Stage(ordinal) if ordinal == number(2)));
		assert_eq!(
			custody.stage(&key, &peer(3), number(1), first, reopened_dm()),
			Err(Refusal::Conflict)
		);
		let mut next = attempt(route(2), 7);
		next.ordinal = number(2);
		custody
			.stage(&key, &peer(3), number(1), next.clone(), reopened_dm())
			.unwrap();
		assert!(
			matches!(reopened(&custody).retry(&key, &peer(3), route(2), 0).unwrap().next, Next::Resend(exact) if exact == next)
		);
		assert!(custody.retire(&key));
		assert!(reopened(&custody).is_empty());
	}

	#[test]
	fn continuation_cannot_move_to_another_directory_or_registration() {
		let (key, mut custody) = initial();
		let mut another_registration = peer(3);
		another_registration.registration = serde_json::from_str(r#""replacement-peer""#).unwrap();
		for other in [peer(4), another_registration] {
			assert!(custody.keys_for_peer(&[4; 33], &other, 0).is_empty());
			assert!(matches!(custody.retry(&key, &other, route(2), 0), Err(Refusal::Absent)));
			assert_eq!(
				custody.stage(&key, &other, number(1), attempt(route(2), 6), reopened_dm()),
				Err(Refusal::Conflict),
			);
		}
	}

	#[test]
	fn continuation_credentials_stay_off_workspace_pages() {
		let (key, mut custody) = initial();
		custody
			.stage(&key, &peer(3), number(1), attempt(route(1), 6), reopened_dm())
			.unwrap();
		let workspace = super::super::encode_workspace(&workspace::Intent::empty(), Default::default()).unwrap();
		let provenance = encode(&Origins::default(), &Bridges::default(), &custody).unwrap();
		for private in [crate::fields::lower_hex(&[5; 32]), crate::fields::lower_hex(&[6; 32])] {
			let includes = |page: &Vec<u8>| page.windows(private.len()).any(|window| window == private.as_bytes());
			assert!(provenance.iter().any(includes));
			assert!(!workspace.iter().any(includes));
		}
		assert!(decode(&[]).unwrap().continuations.is_empty());
		let legacy = pages::encode(super::super::PROVENANCE.id, br#"{"outgoing":[],"bridges":[]}"#).unwrap();
		let payloads = legacy.iter().map(Vec::as_slice).collect::<Vec<_>>();
		assert!(decode(&payloads).unwrap().continuations.is_empty());
	}

	#[test]
	fn continuation_custody_refuses_growth_without_evicting_an_existing_turn() {
		let (first, mut custody) = initial();
		let grant = [4; 33];
		let credential = Credential {
			generation: number(1),
			secret: Secret::new([5; 32]).unwrap(),
		};
		for index in 0..continuation::MAX_TURNS {
			let key = Key::new([(index + 10) as u8; 32], grant);
			let result = custody.insert_if_new(
				key,
				peer(3),
				route(10),
				workspace::Id::new("original-dm".into()).unwrap(),
				credential.clone(),
				0,
			);
			assert_eq!(
				result,
				if index < continuation::MAX_TURNS - 1 {
					Ok(true)
				} else {
					Err(Refusal::Capacity)
				},
			);
		}
		let saved = reopened(&custody);
		assert_eq!(saved.keys_for_peer(&grant, &peer(3), 0).len(), continuation::MAX_TURNS);
		assert!(saved.retry(&first, &peer(3), route(2), 0).is_ok());
		assert_eq!(
			saved.keys_for_peer(&grant, &peer(3), 299_999).len(),
			continuation::MAX_TURNS
		);
		assert!(saved.keys_for_peer(&grant, &peer(3), 300_000).is_empty());
		assert!(matches!(
			saved.retry(&first, &peer(3), route(2), 300_000),
			Err(Refusal::Absent)
		));
		let mut custody = saved;
		let fresh = Key::new([100; 32], grant);
		custody
			.insert_if_new(
				fresh.clone(),
				peer(3),
				route(10),
				workspace::Id::new("original-dm".into()).unwrap(),
				credential,
				300_000,
			)
			.unwrap();
		assert!(reopened(&custody).keys_for_peer(&grant, &peer(3), 300_000).as_slice() == [fresh]);
	}
}
