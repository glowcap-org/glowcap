//! Baseline validation, resource selection and the limits of a reviewed change.
use super::*;
use rooms_platform::storage;
#[derive(Deserialize, serde::Serialize, Clone, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub(super) struct Baseline {
	#[serde(default)]
	pub(super) retire: Vec<String>,
	#[serde(default)]
	pub(super) rename: Vec<Rename>,
	pub(super) owner: String,
	#[serde(default)]
	pub(super) operations: bool,
	#[serde(default)]
	pub(super) operate_bots: bool,
	#[serde(default)]
	pub(super) rooms: Vec<Room>,
	#[serde(default)]
	pub(super) bots: std::collections::BTreeMap<String, profile::Bot>,
}
#[derive(Deserialize, serde::Serialize, Clone, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub(super) struct Room {
	pub(super) name: String,
	pub(super) policy: String,
	#[serde(default)]
	pub(super) members: profile::Members,
	#[serde(default, skip_serializing_if = "Vec::is_empty")]
	pub(super) admit: Vec<String>,
}
#[derive(Deserialize, serde::Serialize, Clone, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub(super) struct Rename {
	pub(super) from: String,
	pub(super) to: String,
}
impl Baseline {
	pub(super) fn validate(&self) -> Result<()> {
		use rooms_application::room::inbox::{nick_key, valid_nick};
		if self.rooms.len() > 64 || self.bots.len() + self.retire.len() > 64 {
			return Err("at most 64 rooms and 64 members per baseline".into());
		}
		let mut names = BTreeSet::new();
		if !valid_nick(&self.owner) {
			return Err("invalid owner nickname".into());
		}
		names.insert(nick_key(&self.owner));
		for bot in self
			.bots
			.keys()
			.chain(&self.retire)
			.chain(self.rename.iter().map(|r| &r.from))
		{
			if bot.len() > 32
				|| bot.starts_with('-')
				|| !valid_nick(bot)
				|| !bot
					.bytes()
					.all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
				|| !names.insert(nick_key(bot))
			{
				return Err("invalid or repeated member".into());
			}
		}
		for bot in self.bots.values() {
			bot.validate()?;
		}
		let mut targets = BTreeSet::new();
		for r in &self.rename {
			if !self.bots.contains_key(&r.to) || !targets.insert(&r.to) {
				return Err("invalid rename".into());
			}
		}
		let mut rooms = BTreeSet::new();
		for room in &self.rooms {
			if room.name.trim() != room.name
				|| room.name.is_empty()
				|| room.name.encode_utf16().count() > 32
				|| room.name.chars().any(char::is_control)
				|| !rooms.insert(&room.name)
				|| RoomPolicy::from_preset(&room.policy).is_none()
			{
				return Err("invalid room, repeated room or unknown policy".into());
			}
			let mut permitted = BTreeSet::new();
			for bot in &room.admit {
				if !self.bots.contains_key(bot) || !permitted.insert(bot) {
					return Err("admission requires distinct registered bots".into());
				}
			}
			let mut seen = BTreeSet::new();
			if let profile::Members::Named(members) = &room.members {
				for member in members {
					if !self.bots.contains_key(member) || !seen.insert(member) {
						return Err("undeclared or repeated room member".into());
					}
				}
			}
		}
		Ok(())
	}
}
pub(super) fn load(source: &Path) -> Result<Baseline> {
	let cfg: Baseline = serde_json::from_slice(
		&storage::read(&source.join("baseline.json"), 1024 * 1024)?.ok_or("missing baseline.json")?,
	)?;
	Ok(cfg)
}
pub(super) fn includes(node: &str, step: &Value) -> bool {
	step["target"].as_str().is_some_and(|key| contains(node, key))
}
pub(super) fn contains(node: &str, target: &str) -> bool {
	match node {
		"rooms" => target.starts_with("room/"),
		"bots" => target.starts_with("bot/"),
		"owner" => target == node,
		_ => (node.starts_with("room/") || node.starts_with("bot/")) && target == node,
	}
}
pub(super) fn reviewed(previous: &Value, node: &str, events: &[Value]) -> bool {
	let Some(before) = previous["steps"].as_array() else {
		return false;
	};
	// Never silently pull a changed prerequisite into a scoped repair.
	events
		.iter()
		.filter(|e| e["status"] == "planned")
		.all(|e| includes(node, e) && before.contains(e))
}

#[cfg(test)]
mod tests {
	use super::*;
	#[test]
	fn a_repair_cannot_expand_into_new_work_after_review() {
		let step = json!({"target":"room/desk","status":"planned","message":"restore private policy"});
		let previous = json!({"steps":[step]});
		let allows = |node: &str, events: &[Value]| reviewed(&previous, node, events);
		assert!(allows("room/desk", std::slice::from_ref(&step)));
		assert!(!allows("bot/desk", std::slice::from_ref(&step)));
		assert!(allows("rooms", std::slice::from_ref(&step)));
		assert!(!allows("bots", std::slice::from_ref(&step)));
		let unseen = json!({"target":"room/office","status":"planned"});
		assert!(!allows("rooms", &[unseen]));
		let extra = json!({"target":"owner","status":"planned","message":"grant operator"});
		assert!(!allows("room/desk", &[step, extra]));
	}
	fn baseline() -> Baseline {
		serde_json::from_value(json!({"owner":"pat","bots":{"one":{"harness":"claude","permission":"safe"},"two":{"harness":"pi","permission":"full"}},"rooms":[
 {"name":"a","policy":"private","members":"all"},{"name":"b","policy":"open","members":["two"]}],
 "rename":[{"from":"prior","to":"one"}],"retire":["other"]}))
		.unwrap()
	}
	#[test]
	fn scoped_registration_keeps_only_required_resources() {
		let cfg = baseline();
		let keys = |node| {
			let graph = cfg.register(Some(node)).unwrap();
			assert_eq!(graph.dependencies["bot/two"], ["owner", "room/a", "room/b"]);
			graph.layers.into_iter().flatten().map(|r| r.key).collect::<Vec<_>>()
		};
		assert_eq!(keys("rooms"), ["owner", "room/a", "room/b"]);
		assert_eq!(keys("bot/one"), ["owner", "room/a", "bot/one"]);
		assert_eq!(keys("bots"), ["owner", "room/a", "room/b", "bot/one", "bot/two"]);
		for bad in ["bot/../one", "bot/other", "room/missing", "retire/other", ""] {
			assert!(cfg.register(Some(bad)).is_err());
		}
	}
	#[test]
	fn reject_overlapping_or_ambiguous_targets_before_writes() {
		let cfg = baseline();
		cfg.validate().unwrap();
		for name in ["../one", "two", "prior", "pat"] {
			let mut invalid = cfg.clone();
			invalid.retire.push(name.into());
			assert!(invalid.validate().is_err());
		}
		let mut cfg = cfg;
		cfg.rooms.push(cfg.rooms[0].clone());
		assert!(cfg.validate().is_err());
	}
}
