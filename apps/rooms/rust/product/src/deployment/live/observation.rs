//! Private action identities never cross the view boundary. A revision and
//! scope select an immutable set. Display text is not an authorization input.
use rooms_application::content::session::workspace;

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
		agent: Option<String>,
	},
	Seat,
	Start,
	Control(Option<[u8; 32]>),
	Stop,
}
impl Change {
	pub fn describe(&self, steps: &mut Vec<String>) {
		let message = match self {
			Self::Register(name) => format!("Register the shared session as {name}"),
			Self::RenameOwner { from, to } => format!("Rename the shared session from {from} to {to}"),
			Self::Grant(id, _) => format!("Grant {id}"),
			Self::Manage { policy, source } => match source {
				Management::Create => format!("Create and manage a {policy} room"),
				Management::Recover(_) => "Recover management of the joined room".into(),
				Management::Join(_) => "Join the listed room and recover management".into(),
			},
			Self::Entrance(_) => "Save the link to rejoin this room".into(),
			Self::Policy { from, to } => format!("Change policy from {from} to {to}"),
			Self::Prepare {
				previous,
				files,
				project,
				agent,
				..
			} => {
				if agent.is_some() && (!files.is_empty() || project.is_some()) {
					steps.push("Stop the bot before updating it".into());
				}
				if let Some(name) = previous {
					steps.push(format!("Rename from {name}"))
				}
				if !files.is_empty() {
					steps.push(format!("Install {}", files.join(", ")))
				}
				if let Some((project, commit)) = project {
					steps.push(format!("Check out {project} at {:.12}", commit))
				}
				if files.is_empty() && project.is_none() && previous.is_none() {
					steps.push("Prepare the bot session".into());
				}
				return;
			}
			Self::Seat => "Grant membership".into(),
			Self::Start => "Start after checking room memberships".into(),
			Self::Control(_) => "Let the shared session control every turn".into(),
			Self::Stop => "Stop the bot and keep its identity and data".into(),
		};
		steps.push(message);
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
#[cfg(test)]
mod tests {
	use super::*;
	use serde_json::json;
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
}
