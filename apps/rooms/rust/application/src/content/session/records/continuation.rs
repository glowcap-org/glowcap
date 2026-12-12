//! Private custody of the credential that can move one pending direct turn.
use super::super::{
	custody::{DirectAccess, DirectInbox, DirectoryAccess, FieldKey},
	workspace::{Direct, Id},
};
use crate::{
	fields::{Hex, List, Text},
	room::subject::link_shaped,
};
use alloc::{string::String, vec::Vec};
use core::num::NonZeroU64;
use serde::{Deserialize, Serialize};

pub const MAX_TURNS: usize = 8;
/// Workspace retention bounds discovery and storage. The bot's monotonic deadline owns turn expiry.
const OFFER_RETENTION_MS: u64 = 5 * 60 * 1000;

/// The issuer's private turn identity and the asking workspace's original posting grant.
/// The owner supplies the grant from admission, independently of the replacement route.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Key {
	turn: Hex<32>,
	grant: Hex<33>,
}
impl Key {
	pub fn new(turn: [u8; 32], grant: [u8; 33]) -> Self {
		Self {
			turn: Hex(turn),
			grant: Hex(grant),
		}
	}

	pub fn turn(&self) -> &[u8; 32] {
		self.turn.bytes()
	}
}

/// Exact installed route coordinates. This record keeps no capability to the old inbox.
#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Route {
	pub access: FieldKey<DirectAccess>,
	pub inbox: FieldKey<DirectInbox>,
}

/// A peer is reached through the same held directory and registration after
/// the local contact renews its callback. A nickname is only presentation.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Peer {
	pub directory: FieldKey<DirectoryAccess>,
	pub registration: Text<64, true>,
}

impl Peer {
	pub fn of(row: &Direct) -> Option<Self> {
		let introduction = row.introduction.as_ref()?;
		Some(Self {
			directory: introduction.access,
			registration: introduction.registration.clone(),
		})
	}
}

/// Only private storage and the authenticated peer protocol read these bytes.
#[derive(Clone, PartialEq, Eq)]
pub struct Secret(Hex<32>);
impl Secret {
	pub fn new(bytes: [u8; 32]) -> Option<Self> {
		(bytes != [0; 32]).then_some(Self(Hex(bytes)))
	}
	pub fn bytes(&self) -> &[u8; 32] {
		self.0.bytes()
	}
}

#[derive(Clone, PartialEq, Eq)]
pub struct Credential {
	pub generation: NonZeroU64,
	pub secret: Secret,
}

#[derive(Clone, PartialEq, Eq)]
pub struct Attempt {
	pub route: Route,
	pub ordinal: NonZeroU64,
	pub successor: Secret,
}

/// One attempt in a turn, with ordinals starting over on credential rotation.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct AttemptId {
	pub generation: NonZeroU64,
	pub ordinal: NonZeroU64,
}

/// A transcript watch from the issuer, bound in custody to the receiving route.
#[derive(Clone, PartialEq, Eq, Serialize)]
#[serde(transparent)]
pub struct Watch(String);

impl Watch {
	pub fn new(link: String) -> Option<Self> {
		link_shaped(&link).then_some(Self(link))
	}

	pub fn link(&self) -> &str {
		&self.0
	}
}

impl<'de> Deserialize<'de> for Watch {
	fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
		Watch::new(String::deserialize(deserializer)?)
			.ok_or_else(|| serde::de::Error::custom("invalid continued direct turn watch"))
	}
}

/// The private owner can retain this view while it performs a peer operation.
#[derive(Clone)]
pub struct Retry {
	pub current: Credential,
	pub next: Next,
	pub watch: Option<Watch>,
}

#[derive(Clone)]
pub enum Next {
	Current,
	Stage(NonZeroU64),
	Resend(Attempt),
	/// Verify the active candidate with the issuer before staging on a new inbox.
	Verify(Attempt),
}

/// An authoritative result for the exact attempt. A transport error or a
/// read that merely saw the predecessor must leave the staged attempt waiting.
#[derive(Clone)]
pub enum Outcome {
	Accepted {
		generation: NonZeroU64,
		watch: Option<Watch>,
	},
	/// The issuer proved this attempt cannot commit, including any late delivery.
	CannotCommit(NonZeroU64),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
	Capacity,
	Absent,
	Conflict,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Row {
	key: Key,
	peer: Peer,
	#[serde(with = "StoredCredential")]
	current: Credential,
	current_route: Route,
	conversation: Id,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	watch: Option<Watch>,
	received_at: u64,
	last_ordinal: u64,
	staged: Option<Staged>,
}

#[derive(Serialize, Deserialize)]
#[serde(remote = "Credential", deny_unknown_fields)]
struct StoredCredential {
	generation: NonZeroU64,
	#[serde(with = "secret")]
	secret: Secret,
}

/// The workspace owner stages a whole graph replacement before sending an attempt.
#[derive(Default)]
pub struct Custody(List<Row, MAX_TURNS>);
impl Custody {
	pub fn is_empty(&self) -> bool {
		self.0.is_empty()
	}

	/// Find the original grant's turn identities after a workspace reload
	/// without consulting its displayed or archived lines.
	pub fn keys_for_peer(&self, grant: &[u8; 33], peer: &Peer, now: u64) -> Vec<Key> {
		self.0
			.as_slice()
			.iter()
			.filter(|row| row.key.grant.bytes() == grant && row.peer == *peer && retained(row, now))
			.map(|row| row.key.clone())
			.collect()
	}

	pub fn insert(
		&mut self,
		key: Key,
		peer: Peer,
		route: Route,
		conversation: Id,
		current: Credential,
		now: u64,
	) -> Result<(), Refusal> {
		self.insert_if_new(key, peer, route, conversation, current, now)
			.map(|_| ())
	}

	/// An exact replay has already committed and needs no graph replacement.
	pub fn insert_if_new(
		&mut self,
		key: Key,
		peer: Peer,
		route: Route,
		conversation: Id,
		current: Credential,
		now: u64,
	) -> Result<bool, Refusal> {
		if let Some(found) = self
			.0
			.as_slice()
			.iter()
			.find(|row| row.key == key && retained(row, now))
		{
			return if found.peer == peer
				&& found.current == current
				&& found.current_route == route
				&& found.conversation == conversation
			{
				Ok(false)
			} else {
				Err(Refusal::Conflict)
			};
		}
		// Keep reads side-effect free. New offers reuse slots after the hard
		// window even if the old bot or route vanished before sending retire.
		for at in (0..self.0.as_slice().len()).rev() {
			if !retained(&self.0.as_slice()[at], now) {
				self.0.remove(at);
			}
		}
		self.0
			.try_push(Row {
				key,
				peer,
				current,
				current_route: route,
				conversation,
				watch: None,
				received_at: now,
				last_ordinal: 0,
				staged: None,
			})
			.map(|_| true)
			.map_err(|_| Refusal::Capacity)
	}

	pub fn retry(&self, key: &Key, peer: &Peer, route: Route, now: u64) -> Result<Retry, Refusal> {
		let row = self
			.0
			.as_slice()
			.iter()
			.find(|row| row.key == *key && row.peer == *peer && retained(row, now))
			.ok_or(Refusal::Absent)?;
		let next = match row.staged.as_ref().map(|staged| &staged.attempt) {
			None if row.current_route == route => Next::Current,
			None => Next::Stage(next_ordinal(row.last_ordinal)?),
			Some(attempt) if attempt.route == route => Next::Resend(attempt.clone()),
			Some(attempt) => Next::Verify(attempt.clone()),
		};
		Ok(Retry {
			current: row.current.clone(),
			watch: matches!(next, Next::Current).then(|| row.watch.clone()).flatten(),
			next,
		})
	}

	pub fn stage(
		&mut self,
		key: &Key,
		peer: &Peer,
		generation: NonZeroU64,
		attempt: Attempt,
		conversation: Id,
	) -> Result<(), Refusal> {
		let row = self.row(key)?;
		if row.peer != *peer
			|| row.current.generation != generation
			|| generation.checked_add(1).is_none()
			|| row.current.secret == attempt.successor
			|| row.current_route == attempt.route
		{
			return Err(Refusal::Conflict);
		}
		match &row.staged {
			Some(prior) if prior.attempt == attempt && prior.conversation == conversation => Ok(()),
			Some(_) => Err(Refusal::Conflict),
			None if next_ordinal(row.last_ordinal)? == attempt.ordinal => {
				row.last_ordinal = attempt.ordinal.get();
				row.staged = Some(Staged { attempt, conversation });
				Ok(())
			}
			None => Err(Refusal::Conflict),
		}
	}

	/// A local retry can observe the same authenticated outcome after its write committed.
	pub fn settle(&mut self, key: &Key, attempt: &Attempt, outcome: Outcome) -> Result<bool, Refusal> {
		let row = self.row(key)?;
		let Some(staged) = row.staged.as_ref().filter(|staged| &staged.attempt == attempt) else {
			return match outcome {
				Outcome::Accepted { generation, watch }
					if row.current.generation == generation
						&& row.current.secret == attempt.successor
						&& row.current_route == attempt.route
						&& (watch.is_none() || row.watch == watch) =>
				{
					Ok(false)
				}
				Outcome::CannotCommit(generation)
					if row.current.generation == generation
						&& row.staged.is_none()
						&& row.last_ordinal == attempt.ordinal.get() =>
				{
					Ok(false)
				}
				_ => Err(Refusal::Conflict),
			};
		};
		match outcome {
			Outcome::Accepted { generation, watch } if row.current.generation.checked_add(1) == Some(generation) => {
				row.current = Credential {
					generation,
					secret: attempt.successor.clone(),
				};
				row.current_route = attempt.route;
				row.conversation = staged.conversation.clone();
				row.watch = watch;
				row.last_ordinal = 0;
			}
			Outcome::CannotCommit(generation) if row.current.generation == generation => {}
			_ => return Err(Refusal::Conflict),
		}
		row.staged = None;
		Ok(true)
	}

	/// The issuer can remove its exact turn on a route still current or
	/// staged in the asking workspace.
	pub fn retire_offer(&mut self, turn: &[u8; 32], peer: &Peer, route: Route) -> Result<bool, Refusal> {
		let mut known = false;
		let mut removed = false;
		for at in (0..self.0.as_slice().len()).rev() {
			let row = &self.0.as_slice()[at];
			if row.key.turn() == turn && row.peer == *peer {
				known = true;
				if row.current_route == route || row.staged.as_ref().is_some_and(|staged| staged.attempt.route == route)
				{
					self.0.remove(at);
					removed = true;
				}
			}
		}
		if known && !removed {
			return Err(Refusal::Conflict);
		}
		Ok(removed)
	}

	/// Explicit user closure revokes this conversation and any move into it.
	/// Transport loss keeps these bindings so a reload can continue the turn.
	pub fn retire_conversation(&mut self, id: &str) {
		for at in (0..self.0.as_slice().len()).rev() {
			let row = &self.0.as_slice()[at];
			if row.conversation.text().as_str() == Some(id)
				|| row
					.staged
					.as_ref()
					.is_some_and(|staged| staged.conversation.text().as_str() == Some(id))
			{
				self.0.remove(at);
			}
		}
	}

	pub fn retire(&mut self, key: &Key) -> bool {
		let Some(at) = self.0.as_slice().iter().position(|row| row.key == *key) else {
			return false;
		};
		self.0.remove(at);
		true
	}

	fn row(&mut self, key: &Key) -> Result<&mut Row, Refusal> {
		self.0
			.as_mut_slice()
			.iter_mut()
			.find(|row| row.key == *key)
			.ok_or(Refusal::Absent)
	}
}

fn retained(row: &Row, now: u64) -> bool {
	now.saturating_sub(row.received_at) < OFFER_RETENTION_MS
}

fn next_ordinal(prior: u64) -> Result<NonZeroU64, Refusal> {
	prior.checked_add(1).and_then(NonZeroU64::new).ok_or(Refusal::Capacity)
}

pub(super) mod codec {
	use super::*;

	pub fn serialize<S: serde::Serializer>(value: &Custody, serializer: S) -> Result<S::Ok, S::Error> {
		value.0.serialize(serializer)
	}

	pub fn deserialize<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<Custody, D::Error> {
		let rows = List::<Row, MAX_TURNS>::deserialize(deserializer)?;
		for (at, row) in rows.as_slice().iter().enumerate() {
			if rows.as_slice()[..at].iter().any(|prior| prior.key == row.key)
				|| row.staged.as_ref().is_some_and(|staged| {
					let attempt = &staged.attempt;
					row.current.generation.checked_add(1).is_none()
						|| row.current.secret == attempt.successor
						|| row.current_route == attempt.route
						|| row.last_ordinal != attempt.ordinal.get()
				}) {
				return Err(serde::de::Error::custom("invalid turn continuation custody"));
			}
		}
		Ok(Custody(rows))
	}
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Staged {
	#[serde(with = "StoredAttempt")]
	attempt: Attempt,
	conversation: Id,
}

#[derive(Serialize, Deserialize)]
#[serde(remote = "Attempt", deny_unknown_fields)]
struct StoredAttempt {
	route: Route,
	ordinal: NonZeroU64,
	#[serde(with = "secret")]
	successor: Secret,
}

#[cfg(test)]
mod retirement_tests;

mod secret {
	use super::*;
	pub fn serialize<S: serde::Serializer>(value: &Secret, serializer: S) -> Result<S::Ok, S::Error> {
		value.0.serialize(serializer)
	}
	pub fn deserialize<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<Secret, D::Error> {
		Secret::new(Hex::<32>::deserialize(deserializer)?.0)
			.ok_or_else(|| serde::de::Error::custom("invalid continuation secret"))
	}
}
