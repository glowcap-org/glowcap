//! Private action identities never cross the view boundary. A revision and
//! scope select an immutable set. Display text is not an authorization input.
use super::*;
use std::collections::BTreeMap;

#[derive(Clone, PartialEq, Eq)]
pub enum Change {
	Register(String),
	RenameOwner {
		from: String,
		to: String,
	},
	Grant(&'static str, [u8; 32]),
	Manage {
		policy: String,
		existing: Option<String>,
	},
	Entrance(String),
	Policy {
		from: String,
		to: String,
	},
	Prepare {
		previous: Option<String>,
		files: Vec<&'static str>,
		project: Option<String>,
		session: Option<String>,
		agent: Option<String>,
	},
	Seat,
	Start,
	Control(Option<[u8; 32]>),
	Stop,
}
impl Change {
	pub fn message(&self) -> String {
		match self {
			Self::Register(name) => format!("Register the shared session as {name}"),
			Self::RenameOwner { from, to } => format!("Rename the shared session from {from} to {to}"),
			Self::Grant(id, _) => format!("Grant {id}"),
			Self::Manage { policy, existing } => format!(
				"{} a {policy} room",
				if existing.is_some() {
					"Recover management of"
				} else {
					"Create and manage"
				}
			),
			Self::Entrance(_) => "Keep the room entrance".into(),
			Self::Policy { from, to } => format!("Change policy from {from} to {to}"),
			Self::Prepare {
				previous,
				files,
				project,
				..
			} => {
				let mut steps = vec![];
				if let Some(name) = previous {
					steps.push(format!("Rename from {name}"))
				}
				if !files.is_empty() {
					steps.push(format!("Install {}", files.join(", ")))
				}
				if let Some(project) = project {
					steps.push(format!("Check out {project}"))
				}
				steps.push("Prepare the bot session".into());
				steps.join(". ")
			}
			Self::Seat => "Grant membership".into(),
			Self::Start => "Start the agent after verifying its seats".into(),
			Self::Control(_) => "Give the shared session control of every turn".into(),
			Self::Stop => "Stop the bot and retain its identity and volumes".into(),
		}
	}
}
#[derive(Clone, PartialEq, Eq)]
pub struct Observation {
	pub identity: Option<String>,
	pub changes: Vec<Change>,
}
impl Observation {
	pub fn new(identity: Option<String>, changes: Vec<Change>) -> Self {
		Self { identity, changes }
	}
}
pub type Plan = BTreeMap<String, Observation>;
pub fn approved(review: &Plan, current: &Plan, node: &str) -> bool {
	current.iter().all(|(key, now)| {
		let Some(before) = review.get(key) else { return false };
		before.identity == now.identity
			&& (now.changes.is_empty()
				|| intent::contains(node, &resources::group(key))
					&& now.changes.iter().all(|change| before.changes.contains(change)))
	})
}
pub fn offers(plan: &Plan) -> Value {
	let mut offers = BTreeSet::new();
	for (key, obs) in plan {
		if obs.changes.is_empty() {
			continue;
		}
		let node = resources::group(key);
		if !intent::contains(&node, &node) {
			continue;
		}
		if node.starts_with("bot/") {
			offers.insert("bots".to_owned());
		}
		if node.starts_with("room/") {
			offers.insert("rooms".to_owned());
		}
		offers.insert(node);
	}
	Value::Object(offers.into_iter().map(|k| (k, Value::Bool(true))).collect())
}
#[cfg(test)]
mod tests {
	use super::*;
	#[test]
	fn approval_binds_resource_identity_and_parameters_even_with_identical_copy() {
		let observe = |id: &str, digest| {
			Plan::from([(
				"bot/a".into(),
				Observation::new(Some(id.into()), vec![Change::Control(Some([digest; 32]))]),
			)])
		};
		let original = observe("first", 1);
		assert!(approved(&original, &original, "bots"));
		assert!(!approved(&original, &original, "rooms"));
		assert!(!approved(&original, &observe("second", 1), "bots"));
		assert!(!approved(&original, &observe("first", 2), "bots"));
		let mut expanded = original.clone();
		expanded.insert(
			"owner".into(),
			Observation::new(None, vec![Change::Register("pat".into())]),
		);
		assert!(!approved(&expanded, &expanded, "bot/a"));
	}
}
