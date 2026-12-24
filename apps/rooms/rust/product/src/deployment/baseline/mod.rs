//! Baseline validation, resource selection and the limits of a reviewed change.
pub(super) mod profile;
pub(super) mod schedule;
mod scope;
use super::Result;
use rooms_application::room::policy::RoomPolicy;
pub(super) use schedule::Step;
pub(super) use scope::Scope;
use serde::Deserialize;
use std::collections::{BTreeMap, BTreeSet};

// These JSON arrays describe sets. Normalize once on input, keeping
// duplicates visible until validation. All consumers see the same order.
fn ordered<'de, T: Deserialize<'de> + Ord, D: serde::Deserializer<'de>>(
	input: D,
) -> std::result::Result<Vec<T>, D::Error> {
	let mut values = Vec::<T>::deserialize(input)?;
	values.sort_unstable();
	Ok(values)
}
fn rooms_by_name<'de, D: serde::Deserializer<'de>>(input: D) -> std::result::Result<Vec<Room>, D::Error> {
	let mut rooms = Vec::<Room>::deserialize(input)?;
	rooms.sort_unstable_by(|a, b| a.name.cmp(&b.name));
	Ok(rooms)
}

#[derive(Deserialize, serde::Serialize, Clone, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub(super) enum Members {
	All,
	#[serde(untagged)]
	Named(#[serde(deserialize_with = "ordered")] Vec<String>),
}
impl Default for Members {
	fn default() -> Self {
		Self::Named(Vec::new())
	}
}
impl Members {
	pub(super) fn includes(&self, name: &str) -> bool {
		match self {
			Self::All => true,
			Self::Named(names) => names.binary_search_by(|member| member.as_str().cmp(name)).is_ok(),
		}
	}
}

const MAX_BOTS: usize = 64;
const MAX_ROOMS: usize = 64;
#[derive(Deserialize, serde::Serialize, Clone, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub(super) struct Baseline {
	pub(super) owner: String,
	#[serde(default, deserialize_with = "ordered")]
	pub(super) operations: Vec<Operation>,
	#[serde(default, deserialize_with = "rooms_by_name")]
	pub(super) rooms: Vec<Room>,
	#[serde(default, deserialize_with = "decode_bots")]
	pub(super) bots: BTreeMap<String, Member>,
}
#[derive(Deserialize, serde::Serialize, Clone, PartialEq, Eq, PartialOrd, Ord)]
#[serde(deny_unknown_fields)]
pub(super) struct Operation {
	pub(super) session: String,
	pub(super) capability: String,
}
pub(super) const SHARED: &str = "@shared";

/// Resolve a session key against the target included in this report.
pub(super) fn session_name<'a>(target: &'a serde_json::Value, key: &'a str) -> &'a str {
	let name = if key == SHARED {
		&target["owner"]
	} else {
		&target["bots"][key]["nickname"]
	};
	name.as_str().unwrap_or(key)
}

fn shared() -> String {
	SHARED.to_owned()
}

#[derive(Deserialize, serde::Serialize, Clone, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub(super) struct Room {
	#[serde(default = "shared")]
	pub(super) manager: String,
	pub(super) name: String,
	#[serde(with = "preset")]
	pub(super) policy: RoomPolicy,
	#[serde(default)]
	pub(super) members: Members,
	#[serde(default, deserialize_with = "ordered", skip_serializing_if = "Vec::is_empty")]
	pub(super) admit: Vec<String>,
}
// Baselines use the preset name. The Rooms wire format uses three modes.
mod preset {
	use super::*;
	pub fn serialize<S: serde::Serializer>(policy: &RoomPolicy, serializer: S) -> std::result::Result<S::Ok, S::Error> {
		serializer.serialize_str(policy.preset())
	}
	pub fn deserialize<'de, D: serde::Deserializer<'de>>(input: D) -> std::result::Result<RoomPolicy, D::Error> {
		let name = String::deserialize(input)?;
		RoomPolicy::from_preset(&name).ok_or_else(|| serde::de::Error::custom("unknown room policy"))
	}
}
#[derive(Deserialize, serde::Serialize, Clone, PartialEq, Eq)]
#[serde(tag = "state", rename_all = "lowercase", deny_unknown_fields)]
pub(super) enum Member {
	Running(profile::Bot),
	Stopped {},
	Removed {},
}
// A map normally keeps the last value for a duplicate JSON key. Here that
// could turn a reviewed running bot into a stop, or change its permissions.
fn decode_bots<'de, D: serde::Deserializer<'de>>(input: D) -> std::result::Result<BTreeMap<String, Member>, D::Error> {
	use serde::de::{Error, MapAccess, Visitor};
	struct Bots;
	impl<'de> Visitor<'de> for Bots {
		type Value = BTreeMap<String, Member>;
		fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
			f.write_str("unique bot keys")
		}
		fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> std::result::Result<Self::Value, A::Error> {
			let mut bots = BTreeMap::new();
			while let Some(key) = map.next_key::<String>()? {
				if bots.len() == MAX_BOTS {
					return Err(A::Error::custom("too many bots"));
				}
				let std::collections::btree_map::Entry::Vacant(slot) = bots.entry(key) else {
					return Err(A::Error::custom("repeated bot key"));
				};
				slot.insert(map.next_value()?);
			}
			Ok(bots)
		}
	}
	input.deserialize_map(Bots)
}
impl Member {
	pub fn running(&self) -> Option<&profile::Bot> {
		match self {
			Self::Running(spec) => Some(spec),
			Self::Stopped {} | Self::Removed {} => None,
		}
	}
}
pub(super) fn valid_key(key: &str) -> bool {
	key.len() <= 32
		&& !key.starts_with('-')
		&& rooms_application::room::inbox::valid_nick(key)
		&& key
			.bytes()
			.all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
}
impl Baseline {
	pub(super) fn room(&self, name: &str) -> Result<&Room> {
		Ok(&self.rooms[self.room_index(name)?])
	}
	pub(super) fn room_mut(&mut self, name: &str) -> Result<&mut Room> {
		let index = self.room_index(name)?;
		Ok(&mut self.rooms[index])
	}
	fn room_index(&self, name: &str) -> Result<usize> {
		self.rooms
			.binary_search_by(|r| r.name.as_str().cmp(name))
			.map_err(|_| "missing room".into())
	}
	pub(super) fn validate(&self) -> Result<()> {
		use rooms_application::room::inbox::{nick_key, valid_nick};
		if self.rooms.len() > MAX_ROOMS || self.bots.len() > MAX_BOTS {
			return Err(format!("at most {MAX_ROOMS} rooms and {MAX_BOTS} members per baseline").into());
		}
		let mut names = BTreeSet::new();
		if !valid_nick(&self.owner) {
			return Err("invalid owner nickname".into());
		}
		names.insert(nick_key(&self.owner));
		for (key, member) in &self.bots {
			if key == "bot-admin" && matches!(member, Member::Removed {}) {
				return Err("bot-admin is the management inbox and cannot be removed by configuration".into());
			}
			let nickname = member.running().map(|spec| spec.nickname(key)).unwrap_or(key);
			if let Some(spec) = member.running() {
				spec.validate()?;
			}
			for bot in std::iter::once(key.as_str()).chain((nickname != key).then_some(nickname)) {
				if !valid_key(bot) || !names.insert(nick_key(bot)) {
					return Err("invalid or repeated member".into());
				}
			}
		}
		let active = |key: &str| self.bots.get(key).and_then(Member::running).is_some();
		let session = |key: &str| key == SHARED || active(key);
		if !self.operations.is_sorted_by(|a, b| a < b) {
			return Err("duplicate directory assignment".into());
		}
		for op in &self.operations {
			if !session(&op.session) || rooms_application::server::operations::boot_capability(&op.capability).is_none()
			{
				return Err("unknown session or directory capability".into());
			}
		}
		let mut count = self.operations.len();
		for (key, member) in &self.bots {
			let Some(spec) = member.running() else { continue };
			if !spec.operators.is_sorted_by(|a, b| a < b) {
				return Err("duplicate bot operator".into());
			}
			for recipient in &spec.operators {
				if !session(recipient) || recipient == key {
					return Err("a bot operator must be a distinct session other than the bot itself".into());
				}
				count += 1;
			}
		}
		// Bound the fan-out of live authority probes and the public report.
		if count > 256 {
			return Err("at most 256 operation and bot operator links per deployment".into());
		}
		if !self.rooms.is_sorted_by(|a, b| a.name < b.name) {
			return Err("repeated room".into());
		}
		use rooms_application::server::rooms::{RoomKey, room_name_refusal};
		let mut listed = BTreeSet::new();
		for room in &self.rooms {
			if room.name.trim() != room.name || room_name_refusal(&room.name).is_some() {
				return Err("invalid room name".into());
			}
			if room.policy.is_listed() && !listed.insert(RoomKey::public(&room.name)) {
				return Err("listed room names must be distinct ignoring case".into());
			}
			if !session(&room.manager) {
				return Err("a room manager must be a configured session".into());
			}
			if !room.admit.is_sorted_by(|a, b| a < b) {
				return Err("duplicate admission candidate".into());
			}
			for bot in &room.admit {
				if bot == &room.manager || !active(bot) {
					return Err("admission requires distinct registered bots".into());
				}
			}
			if let Members::Named(members) = &room.members {
				if !members.is_sorted_by(|a, b| a < b) {
					return Err("duplicate room member".into());
				}
				for member in members {
					if member == &room.manager || !session(member) {
						return Err("undeclared room member or redundant manager".into());
					}
				}
			}
		}
		Ok(())
	}
}
#[cfg(test)]
mod tests {
	use super::*;
	use serde_json::json;
	fn baseline() -> Baseline {
		serde_json::from_value(json!({"owner":"pat","bots":{"other":{"state":"stopped"},"one":{"nickname":"prior","state":"running","harness":"claude","permission":"safe"},"two":{"state":"running","harness":"pi","permission":"full"}},"rooms":[
 {"name":"a","policy":"private","members":"all"},{"name":"b","policy":"open","members":["two"]}]}))
		.unwrap()
	}
	#[test]
	fn removal_excludes_the_management_inbox_and_every_assignment() {
		let mut target = baseline();
		target.bots.insert("bot-admin".into(), Member::Removed {});
		assert!(target.validate().is_err());
		target.bots.remove("bot-admin");
		target.bots.insert("two".into(), Member::Removed {});
		assert!(target.validate().is_err());
		target.rooms[1].members = Members::All;
		target.validate().unwrap();
		let mut value = serde_json::to_value(target).unwrap();
		value["bots"]["two"]["harness"] = json!("pi");
		assert!(serde_json::from_value::<Baseline>(value).is_err());
	}
	#[test]
	fn saved_policies_keep_their_preset_names() {
		let mut target = serde_json::to_value(baseline()).unwrap();
		for name in ["private", "open", "moderated"] {
			target["rooms"][0]["policy"] = json!(name);
			let cfg: Baseline = serde_json::from_value(target.clone()).unwrap();
			assert_eq!(serde_json::to_value(cfg).unwrap(), target);
		}
		target["rooms"][0]["policy"] = json!("custom");
		assert!(serde_json::from_value::<Baseline>(target).is_err());
	}
	#[test]
	fn every_prerequisite_is_in_an_earlier_stage() {
		let cfg = baseline();
		for scope in [
			Scope::All,
			Scope::Rooms,
			Scope::Bots,
			Scope::parse("seat/two/b").unwrap(),
		] {
			let schedule = cfg.schedule(&scope).unwrap();
			let mut ready = BTreeSet::new();
			for layer in schedule.steps.chunk_by(Step::same_layer) {
				for step in layer {
					assert_eq!(
						step.blocked_by(&schedule.dependencies, |key| ready.contains(key)),
						None,
						"{step}"
					);
					if matches!(step, Step::Stop(_)) {
						assert!(matches!(scope, Scope::All));
						for key in schedule.dependencies.keys() {
							assert_eq!(
								step.blocked_by(&schedule.dependencies, |k| k != key).as_ref(),
								Some(key)
							);
						}
					}
				}
				for step in layer {
					assert!(ready.insert(step.clone()));
				}
			}
			assert_eq!(ready.contains(&Step::Stop("other".into())), matches!(scope, Scope::All));
		}
	}
	#[test]
	fn scoped_registration_keeps_only_required_resources() {
		let cfg = baseline();
		let keys = |node| {
			let schedule = cfg.schedule(&Scope::parse(node).unwrap()).unwrap();
			assert_eq!(
				schedule.dependencies[&Step::Agent("two".into())],
				[
					Step::Session("two".into()),
					Step::Seat("two".into(), "a".into()),
					Step::Seat("two".into(), "b".into())
				]
			);
			schedule.steps.into_iter().map(|r| r.to_string()).collect::<Vec<_>>()
		};
		assert_eq!(keys("seat/two/b"), ["owner", "session/two", "room/b", "seat/two/b"]);
		assert_eq!(keys("rooms"), ["owner", "room/a", "room/b"]);
		assert_eq!(
			keys("bot/one"),
			["owner", "session/one", "room/a", "seat/one/a", "bot/one"]
		);
		assert_eq!(
			keys("bots"),
			[
				"owner",
				"session/one",
				"session/two",
				"room/a",
				"room/b",
				"seat/one/a",
				"seat/two/a",
				"seat/two/b",
				"bot/one",
				"bot/two"
			]
		);
		assert!(cfg.schedule(&Scope::parse("seat/two/missing").unwrap()).is_err());
		for bad in ["bot/../one", "bot/other", "room/missing", "stop/other", ""] {
			assert!(Scope::parse(bad).and_then(|scope| cfg.schedule(&scope)).is_err());
		}
	}
	#[test]
	fn reject_overlapping_or_ambiguous_targets_before_writes() {
		let repeated = r#"{"owner":"pat","bots":{"desk":{"state":"running","harness":"pi","permission":"full"},"desk":{"state":"stopped"}}}"#;
		assert!(serde_json::from_str::<Baseline>(repeated).is_err());
		let cfg = baseline();
		cfg.validate().unwrap();
		for name in ["../one", "prior", "pat"] {
			let mut invalid = cfg.clone();
			invalid.bots.insert(name.into(), Member::Stopped {});
			assert!(invalid.validate().is_err());
		}
		let mut cfg = cfg;
		cfg.rooms.push(cfg.rooms[0].clone());
		assert!(cfg.validate().is_err());
	}
}
