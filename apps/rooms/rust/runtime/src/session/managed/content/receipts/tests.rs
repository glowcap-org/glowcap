//! What the session records for a sender still waiting on a receipt that
//! leaves the replay window (`left`).
/// What a live `effect-result` read of a receipt gives.
#[derive(Debug)]
enum Read {
	Data(&'static str),
	Refused(&'static str),
	Unknown(&'static str),
}

/// A receipt that leaves the replay window answers its waiting sender as a
/// live read of it would: the status `effect-status` reads, and the data or
/// refusal `effect-result` reads, a refusal keeping its reason. A committed
/// result that retains fields records its status and no result.
#[test]
fn a_recorded_answer_reads_as_the_receipt_would() {
	use crate::session::managed::records;
	use rooms_application::{
		content::session::{
			custody::{self, Disposition, Outcome},
			effects::RELEASED_UNKNOWN,
		},
		fields::{List, Text},
	};
	use rooms_glowcap::client::{
		Error,
		workspace::{self, EffectStatus},
	};
	use std::num::NonZeroU64;
	let reason = |text: &str| Text::new(text.into()).unwrap();
	let refusal = "nick-taken: occupied";
	for (disposition, outcome, status, read) in [
		(
			Disposition::Held,
			Outcome::Committed {
				result: Text::new("null".into()).unwrap(),
				retained: List::default(),
			},
			EffectStatus::Committed,
			Some(Read::Data("null")),
		),
		(
			Disposition::Released,
			Outcome::Unknown {
				reason: reason(RELEASED_UNKNOWN),
			},
			EffectStatus::Unknown,
			Some(Read::Unknown(RELEASED_UNKNOWN)),
		),
		(
			Disposition::Adopted,
			Outcome::Committed {
				result: Text::new("null".into()).unwrap(),
				retained: List::new(vec![custody::RetainedField::RoomAccess(custody::Held {
					key: custody::FieldKey::new(NonZeroU64::MIN, NonZeroU64::MIN),
					reference: records::Location { page: 1, field: 2 },
				})])
				.unwrap(),
			},
			EffectStatus::Committed,
			None,
		),
		(
			Disposition::Held,
			Outcome::KnownAbsent,
			EffectStatus::Unsent,
			Some(Read::Data("unsent")),
		),
		(
			Disposition::Held,
			Outcome::Refused {
				reason: reason(refusal),
			},
			EffectStatus::Unsent,
			Some(Read::Refused(refusal)),
		),
		(
			Disposition::Held,
			Outcome::Unknown {
				reason: reason("answer lost"),
			},
			EffectStatus::Unknown,
			Some(Read::Unknown("answer lost")),
		),
	] {
		let receipt = custody::EffectReceipt::<records::Metadata> {
			operation: Text::new("op".into()).unwrap(),
			disposition,
			outgoing: None,
			introduction: None,
			canonical_intent: Text::new("[]".into()).unwrap(),
			resource_generation: NonZeroU64::MIN,
			source: custody::Held {
				key: custody::FieldKey::new(NonZeroU64::MIN, NonZeroU64::MIN),
				reference: records::Location { page: 1, field: 1 },
			},
			targets: List::default(),
			outcome,
		};
		let answer = super::left(&receipt).unwrap();
		assert_eq!(EffectStatus::read(&answer.status).unwrap(), status, "{read:?}");
		let Some(read) = read else {
			assert!(
				answer.result.is_none(),
				"a result that retains fields records no result"
			);
			continue;
		};
		let result = workspace::effect_result(answer.result.expect("a recorded result"));
		match (&read, &result) {
			(Read::Data(data), Ok(value)) => assert_eq!(value.as_str(), Some(*data)),
			(Read::Refused(expected), Err(Error::RefusedObservation(reason)))
			| (Read::Unknown(expected), Err(Error::Observation(reason))) => assert_eq!(reason, expected),
			_ => panic!("{read:?} read back as {result:?}"),
		}
	}
}
