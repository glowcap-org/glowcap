//! Private action identities never cross the view boundary. A revision and
//! scope select an immutable set. Display text is not an authorization input.
use super::*;
use rooms_application::content::session::workspace;
use std::collections::BTreeMap;

/// A workspace conversation and a directory publication have distinct
/// authorities even if the two identifiers happen to have the same text.
#[derive(Clone, PartialEq, Eq)]
pub enum Management {
	Create,
	Recover(workspace::Id),
	Join(rooms_application::fields::Text<{ rooms_application::directory::MAX_PUBLICATION_ID }, true>),
}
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
		source: Management,
	},
	Entrance(workspace::Id),
	Policy {
		from: String,
		to: String,
	},
	Prepare {
		previous: Option<String>,
		files: Vec<&'static str>,
		contents: [u8; 32],
		project: Option<(String, String)>,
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
			Self::Manage { policy, source } => match source {
				Management::Create => format!("Create and manage a {policy} room"),
				Management::Recover(_) => "Recover management of the joined room".into(),
				Management::Join(_) => "Join the listed room and recover management".into(),
			},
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
				if let Some((project, commit)) = project {
					steps.push(format!("Check out {project} at {:.12}", commit))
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
	pub fn covers(&self, now: &Self) -> bool {
		self.identity == now.identity && now.changes.iter().all(|c| self.changes.contains(c))
	}
	pub fn new(identity: Option<String>, changes: Vec<Change>) -> Self {
		Self { identity, changes }
	}
}
pub type Plan = BTreeMap<String, Observation>;
pub fn approved(review: &Plan, current: &Plan, node: &str) -> bool {
	current.iter().all(|(key, now)| {
		let Some(before) = review.get(key) else { return false };
		before.covers(now) && (now.changes.is_empty() || intent::contains(node, &resources::group(key)))
	})
}

/// Only offer work that can be approved in this scope. A bot row is
/// observed last, after its session and all its seats answered. A missing
/// row therefore blocks the whole group but leaves siblings independent.
pub fn offers(plan: &Plan, dependencies: &resources::Dependencies) -> Value {
	let changed: BTreeSet<_> = plan
		.iter()
		.filter(|(_, obs)| !obs.changes.is_empty())
		.map(|(key, _)| resources::group(key))
		.collect();
	let mut offers = serde_json::Map::new();
	let mut blocked = BTreeSet::new();
	for (node, needs) in dependencies {
		if !plan.contains_key(node)
			|| needs
				.iter()
				.any(|key| plan.get(key).is_none_or(|obs| !obs.changes.is_empty()))
		{
			blocked.insert(node);
		} else if changed.contains(node) {
			offers.insert(node.clone(), Value::Bool(true));
		}
	}
	for section in ["rooms", "bots"] {
		if !blocked.iter().any(|key| intent::contains(section, key))
			&& offers.keys().any(|key| intent::contains(section, key))
		{
			offers.insert(section.into(), Value::Bool(true));
		}
	}
	Value::Object(offers)
}
#[cfg(test)]
mod tests {
	use super::*;
	#[test]
	fn approval_never_reinterprets_a_conversation_as_a_listing() {
		let id = json!("same");
		let action = |source| {
			Observation::new(
				None,
				vec![Change::Manage {
					policy: "open".into(),
					source,
				}],
			)
		};
		let reviewed = action(Management::Recover(serde_json::from_value(id.clone()).unwrap()));
		assert!(!reviewed.covers(&action(Management::Join(serde_json::from_value(id).unwrap()))));
		assert!(!reviewed.covers(&action(Management::Create)));
	}

	#[test]
	fn only_independent_repairs_are_offered_when_a_prerequisite_needs_work() {
		let cfg: Baseline = serde_json::from_value(json!({
			"owner": "pat",
			"rooms": [{"name":"work","policy":"private","members":["desk"]}],
			"bots": {
				"desk": {"state":"running","harness":"pi","permission":"full"},
				"other": {"state":"running","harness":"pi","permission":"full"}
			}
		}))
		.unwrap();
		let graph = cfg.register(None).unwrap();
		let mut plan: Plan = graph
			.layers
			.iter()
			.flatten()
			.map(|entry| (entry.key.clone(), Observation::new(None, vec![])))
			.collect();
		let change = |c| Observation::new(None, vec![c]);
		plan.insert(
			"room/work".into(),
			change(Change::Manage {
				policy: "private".into(),
				source: Management::Create,
			}),
		);
		plan.insert("seat/desk/work".into(), change(Change::Seat));
		plan.insert("bot/other".into(), change(Change::Start));
		assert_eq!(
			offers(&plan, &graph.dependencies),
			json!({"rooms":true,"room/work":true,"bot/other":true})
		);
		plan.remove("room/work");
		assert_eq!(offers(&plan, &graph.dependencies), json!({"bot/other":true}));
		plan.insert("room/work".into(), Observation::new(None, vec![]));
		assert_eq!(
			offers(&plan, &graph.dependencies),
			json!({"bots":true,"bot/desk":true,"bot/other":true})
		);
	}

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
