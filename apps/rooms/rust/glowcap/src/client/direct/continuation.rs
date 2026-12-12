//! Private peer wire for one pending direct turn's initial offer and handoff.
use glowcap::Argument;
use rooms_application::{
	content::session::{
		custody::{Coordinate, FieldKey, Role},
		records::continuation::{AttemptId, Route, Secret, Watch},
		workspace::Id,
	},
	live::hosting::ObjectId,
	room::message::LineId,
};
use std::num::NonZeroU64;

/// What a workspace may return after recovering its private pending turns.
pub struct RecoveredTurns {
	pub watches: Vec<Watch>,
	pub retry: bool,
}

impl RecoveredTurns {
	pub fn argument(&self) -> Argument {
		Argument::List(vec![
			Argument::Boolean(self.retry),
			Argument::List(self.watches.iter().map(|watch| watch.link().into()).collect()),
		])
	}

	pub fn decode(value: &Argument) -> Option<Self> {
		let [Argument::Boolean(retry), Argument::List(watches)] = value.as_list()? else {
			return None;
		};
		if watches.len() > rooms_application::content::session::records::continuation::MAX_TURNS {
			return None;
		}
		Some(Self {
			watches: watches
				.iter()
				.map(|link| Watch::new(link.as_str()?.to_owned()))
				.collect::<Option<_>>()?,
			retry: *retry,
		})
	}
}

pub const SENDER: &str = "direct-continuation-sender";
pub const REDEEMER: &str = "direct-continuation-redeemer";
/// The workspace admits the exact attached grant before offering a recovery result.
pub const RECOVERY_READER: &str = "direct-continuation-recovery-reader";
pub const RECOVER: &str = "recover-direct-continuations";
pub const OFFER: &str = "offer-direct-continuation";
pub const OFFER_ARG_COUNT: usize = 3;
pub const RETIRE: &str = "retire-direct-continuation-offer";
pub const RETIRE_ARG_COUNT: usize = 1;
pub const RETIRE_MATERIAL_BYTES: usize = 32;
pub const REDEEM: &str = "redeem-direct-continuation";
pub const VERIFY: &str = "verify-direct-continuation";
pub const REDEMPTION_ARG_COUNT: usize = 4;
/// String and bytes leaves measured by the Loam forwarding admission hook.
pub const OFFER_MATERIAL_BYTES: usize = 32 + 32;
pub const REDEMPTION_MATERIAL_BYTES: usize = 32 + 16 + 32 + 32;

/// The issuer's session sends this only to the attached process inbox.
pub const PROCESS_REQUEST: &str = "direct-continuation-request";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Verb {
	Redeem,
	Verify,
}

impl Verb {
	pub const fn as_str(self) -> &'static str {
		match self {
			Self::Redeem => REDEEM,
			Self::Verify => VERIFY,
		}
	}

	pub fn named(verb: &str) -> Option<Self> {
		match verb {
			REDEEM => Some(Self::Redeem),
			VERIFY => Some(Self::Verify),
			_ => None,
		}
	}
}

pub struct ProcessRequest {
	pub verb: Verb,
	pub object: ObjectId,
	pub conversation: Id,
	pub route: Route,
	pub redemption: Redemption,
}

impl ProcessRequest {
	pub fn arguments(&self) -> Option<Vec<Argument>> {
		let coordinate = |coordinate| serde_json::to_string(&coordinate).ok().map(Argument::String);
		let prefix = [
			self.verb.as_str().into(),
			crate::live::opened(self.object),
			self.conversation.text().as_str()?.into(),
			coordinate(Coordinate::new(Role::DirectAccess, self.route.access))?,
			coordinate(Coordinate::new(Role::DirectInbox, self.route.inbox))?,
		];
		Some(prefix.into_iter().chain(self.redemption.arguments()).collect())
	}

	pub fn decode(args: &[Argument]) -> Option<Self> {
		let [verb, object, conversation, access, inbox, redemption @ ..] = args else {
			return None;
		};
		let conversation = conversation.as_str()?;
		if !Id::accepts_utf16(conversation.encode_utf16()) {
			return None;
		}
		Some(Self {
			verb: Verb::named(verb.as_str()?)?,
			object: crate::live::read_opened(object).ok()?,
			conversation: Id::new(conversation.into())?,
			route: route_keys(access, inbox)?,
			redemption: Redemption::decode(redemption)?,
		})
	}
}

fn route_keys(access: &Argument, inbox: &Argument) -> Option<Route> {
	fn key<K>(argument: &Argument, role: Role) -> Option<FieldKey<K>> {
		let coordinate = Coordinate::decode(argument.as_str()?).ok()?;
		(coordinate.role == role).then(|| coordinate.key.retag())
	}
	Some(Route {
		access: key(access, Role::DirectAccess)?,
		inbox: key(inbox, Role::DirectInbox)?,
	})
}

pub fn read_route(args: &[Argument]) -> Option<Route> {
	let [access, inbox] = args else { return None };
	route_keys(access, inbox)
}

pub struct Offer {
	pub prompt: LineId,
	pub turn: [u8; 32],
	pub secret: Secret,
}

impl Offer {
	pub(in crate::client) fn arguments(&self) -> [Argument; OFFER_ARG_COUNT] {
		[
			Argument::Integer(self.prompt.get() as i64),
			Argument::Bytes(self.turn.to_vec()),
			Argument::Bytes(self.secret.bytes().to_vec()),
		]
	}

	/// Decode only the complete fixed-shape offer. The caller supplies the
	/// authenticated prompt and route provenance independently.
	pub fn decode(args: &[Argument]) -> Option<Self> {
		let [
			Argument::Integer(prompt),
			Argument::Bytes(turn),
			Argument::Bytes(secret),
		] = args
		else {
			return None;
		};
		Some(Self {
			prompt: LineId::new(u64::try_from(*prompt).ok()?)?,
			turn: turn.as_slice().try_into().ok()?,
			secret: Secret::new(secret.as_slice().try_into().ok()?)?,
		})
	}
}

pub(in crate::client) fn retire_arguments(turn: [u8; 32]) -> [Argument; RETIRE_ARG_COUNT] {
	[Argument::Bytes(turn.to_vec())]
}

pub fn read_retirement(args: &[Argument]) -> Option<[u8; 32]> {
	let [Argument::Bytes(turn)] = args else {
		return None;
	};
	turn.as_slice().try_into().ok()
}

/// Both peer methods carry the exact staged candidate. The receiving owner
/// supplies the destination from the installed route that admitted the call.
pub struct Redemption {
	pub turn: [u8; 32],
	pub attempt: AttemptId,
	pub predecessor: Secret,
	pub successor: Secret,
}

impl Redemption {
	pub fn arguments(&self) -> [Argument; REDEMPTION_ARG_COUNT] {
		let mut attempt = [0; 16];
		attempt[..8].copy_from_slice(&self.attempt.generation.get().to_be_bytes());
		attempt[8..].copy_from_slice(&self.attempt.ordinal.get().to_be_bytes());
		[
			Argument::Bytes(self.turn.to_vec()),
			Argument::Bytes(attempt.to_vec()),
			Argument::Bytes(self.predecessor.bytes().to_vec()),
			Argument::Bytes(self.successor.bytes().to_vec()),
		]
	}

	pub fn decode(args: &[Argument]) -> Option<Self> {
		let [
			Argument::Bytes(turn),
			Argument::Bytes(attempt),
			Argument::Bytes(predecessor),
			Argument::Bytes(successor),
		] = args
		else {
			return None;
		};
		let attempt: &[u8; 16] = attempt.as_slice().try_into().ok()?;
		Some(Self {
			turn: turn.as_slice().try_into().ok()?,
			attempt: AttemptId {
				generation: NonZeroU64::new(u64::from_be_bytes(attempt[..8].try_into().ok()?))?,
				ordinal: NonZeroU64::new(u64::from_be_bytes(attempt[8..].try_into().ok()?))?,
			},
			predecessor: Secret::new(predecessor.as_slice().try_into().ok()?)?,
			successor: Secret::new(successor.as_slice().try_into().ok()?)?,
		})
	}
}

/// A successful peer call attests to an exact outcome. A transport refusal
/// or loss does not prove that the operation cannot still commit.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Settlement {
	Accepted(NonZeroU64),
	CannotCommit(NonZeroU64),
	Retired,
}

impl Settlement {
	pub fn argument(self) -> Argument {
		let (kind, generation) = match self {
			Self::Accepted(generation) => (1, generation),
			Self::CannotCommit(generation) => (2, generation),
			Self::Retired => return Argument::Void,
		};
		let mut bytes = Vec::with_capacity(9);
		bytes.push(kind);
		bytes.extend(generation.get().to_be_bytes());
		Argument::Bytes(bytes)
	}

	pub fn decode(argument: &Argument) -> Option<Self> {
		match argument {
			Argument::Void => Some(Self::Retired),
			Argument::Bytes(bytes) => {
				let [kind, generation @ ..] = bytes.as_slice() else {
					return None;
				};
				let generation = NonZeroU64::new(u64::from_be_bytes(generation.try_into().ok()?))?;
				match kind {
					1 => Some(Self::Accepted(generation)),
					2 => Some(Self::CannotCommit(generation)),
					_ => None,
				}
			}
			_ => None,
		}
	}
}

/// Only an accepted move carries a transcript to show on that route. A
/// Verify attests to the previous attempt without disclosing its watch.
pub struct ContinuationReply {
	pub settlement: Settlement,
	pub watch: Option<Watch>,
}

impl ContinuationReply {
	pub fn argument(&self) -> Argument {
		let settlement = self.settlement.argument();
		match &self.watch {
			Some(watch) => Argument::List(vec![settlement, watch.link().into()]),
			None => settlement,
		}
	}

	pub fn decode(argument: &Argument) -> Option<Self> {
		let Argument::List(fields) = argument else {
			return Some(Self {
				settlement: Settlement::decode(argument)?,
				watch: None,
			});
		};
		let [settled, Argument::String(link)] = fields.as_slice() else {
			return None;
		};
		let settlement = Settlement::decode(settled)?;
		if !matches!(settlement, Settlement::Accepted(_)) {
			return None;
		}
		Some(Self {
			settlement,
			watch: Some(Watch::new(link.clone())?),
		})
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn offer_requires_an_exact_prompt_turn_and_nonzero_secret() {
		let offer = Offer {
			prompt: LineId::new(LineId::MAX).unwrap(),
			turn: [1; 32],
			secret: Secret::new([2; 32]).unwrap(),
		};
		let args = offer.arguments();
		let decoded = Offer::decode(&args).unwrap();
		assert_eq!(decoded.prompt, offer.prompt);
		assert_eq!(decoded.turn, offer.turn);
		assert!(decoded.secret == offer.secret);
		assert!(Offer::decode(&args[..2]).is_none());
		assert!(Offer::decode(&[args.as_slice(), &[Argument::Void]].concat()).is_none());

		for (at, replacement) in [
			(0, Argument::Integer(0)),
			(0, Argument::Integer(LineId::MAX as i64 + 1)),
			(0, Argument::Float(1.0)),
			(1, Argument::Bytes(vec![1; 31])),
			(2, Argument::Bytes(vec![2; 33])),
			(2, Argument::Bytes(vec![0; 32])),
		] {
			let mut malformed = args.clone();
			malformed[at] = replacement;
			assert!(Offer::decode(&malformed).is_none());
		}
	}

	#[test]
	fn retirement_names_only_the_exact_turn() {
		let turn = [1; 32];
		let args = retire_arguments(turn);
		assert_eq!(read_retirement(&args), Some(turn));
		assert!(read_retirement(&[]).is_none());
		assert!(read_retirement(&[Argument::Bytes(vec![1; 31])]).is_none());
		assert!(read_retirement(&[Argument::Bytes(vec![1; 33])]).is_none());
		assert!(read_retirement(&[args.as_slice(), &[Argument::Void]].concat()).is_none());
	}

	#[test]
	fn redemption_requires_both_attempt_coordinates_and_credentials() {
		let redemption = Redemption {
			turn: [1; 32],
			attempt: AttemptId {
				generation: NonZeroU64::MAX,
				ordinal: NonZeroU64::MIN,
			},
			predecessor: Secret::new([2; 32]).unwrap(),
			successor: Secret::new([3; 32]).unwrap(),
		};
		let args = redemption.arguments();
		let decoded = Redemption::decode(&args).unwrap();
		assert_eq!(decoded.turn, redemption.turn);
		assert!(decoded.attempt == redemption.attempt);
		assert!(decoded.predecessor == redemption.predecessor);
		assert!(decoded.successor == redemption.successor);
		assert!(Redemption::decode(&args[..3]).is_none());
		for (at, bad) in [(1, vec![4; 15]), (1, vec![0; 16]), (2, vec![0; 32]), (3, vec![0; 32])] {
			let mut malformed = args.clone();
			malformed[at] = Argument::Bytes(bad);
			assert!(Redemption::decode(&malformed).is_none());
		}
	}

	#[test]
	fn settlement_keeps_retirement_distinct_from_a_negative_or_invalid_reply() {
		for value in [
			Settlement::Retired,
			Settlement::Accepted(NonZeroU64::MAX),
			Settlement::CannotCommit(NonZeroU64::MIN),
		] {
			assert_eq!(Settlement::decode(&value.argument()), Some(value));
		}
		assert_eq!(Settlement::decode(&Argument::Bytes(vec![0; 9])), None);
		assert_eq!(Settlement::decode(&Argument::Bytes(vec![1; 8])), None);
		assert_eq!(Settlement::decode(&Argument::Boolean(false)), None);
	}
}
