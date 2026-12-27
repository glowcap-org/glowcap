//! Private action identities never cross the view boundary. A revision and
//! scope select an immutable set. Display text is not an authorization input.
use rooms_application::{content::session::workspace, room::policy::RoomPolicy};

/// A workspace conversation and a directory publication have distinct
/// authorities even if the two identifiers happen to have the same text.
#[derive(Clone, PartialEq, Eq, serde::Serialize)]
pub enum Management {
	Create,
	Recover(workspace::Id),
	Join(rooms_application::fields::Text<{ rooms_application::directory::MAX_PUBLICATION_ID }, true>),
}
#[derive(Clone, PartialEq, Eq, serde::Serialize)]
pub enum Change {
	Register(String),
	RenameOwner {
		from: String,
		to: String,
	},
	Grant(&'static str, [u8; 32]),
	Manage {
		policy: RoomPolicy,
		source: Management,
	},
	Entrance(workspace::Id),
	Policy {
		from: RoomPolicy,
		to: RoomPolicy,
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
	pub fn action(&self) -> &'static str {
		match self {
			Self::Register(_)
			| Self::Manage {
				source: Management::Create,
				..
			}
			| Self::Start => "create",
			Self::Grant(..) | Self::Seat | Self::Control(_) => "grant",
			Self::Stop => "stop",
			Self::Manage { .. }
			| Self::RenameOwner { .. }
			| Self::Entrance(_)
			| Self::Policy { .. }
			| Self::Prepare { .. } => "update",
		}
	}

	pub fn describe(&self, steps: &mut Vec<String>) {
		let message = match self {
			Self::Register(name) => format!("Register the shared session as {name}"),
			Self::RenameOwner { from, to } => format!("Rename the shared session from {from} to {to}"),
			Self::Grant(id, _) => format!("Grant {id}"),
			Self::Manage { policy, source } => match source {
				Management::Create => format!(
					"Create and manage a {} room if absent. Review any existing room separately.",
					policy.preset()
				),
				Management::Recover(_) => "Recover management of the joined room".into(),
				Management::Join(_) => "Join the listed room and recover management".into(),
			},
			Self::Entrance(_) => "Save the link to rejoin this room".into(),
			Self::Policy { from, to } => format!("Change policy from {} to {}", from.preset(), to.preset()),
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
			Self::Control(_) => "Save the operator link for all turns".into(),
			Self::Stop => "Stop the bot and keep its identity and data".into(),
		};
		steps.push(message);
	}
}
#[derive(Clone, PartialEq, Eq, serde::Serialize)]
pub struct Observation {
	pub identity: Option<String>,
	change: Option<Box<Change>>,
}
impl Observation {
	pub fn covers(&self, now: &Self) -> bool {
		self.identity == now.identity && (now.change.is_none() || self.change == now.change)
	}
	// Preparing a session may replace its process. Stopping one removes it.
	// Every other known identity must survive the write and readback.
	pub fn verify(&self, after: &Self) -> Result<(), &'static str> {
		if self.identity.is_some()
			&& self.identity != after.identity
			&& !matches!(self.change(), Some(Change::Prepare { .. } | Change::Stop))
		{
			return Err("The resource was replaced during verification. The next check will show a new plan.");
		}
		match (self.change(), after.change()) {
			(_, None) => Ok(()),
			(Some(Change::Manage { .. } | Change::Entrance(_)), Some(Change::Policy { .. })) => {
				Err("Management is restored. A policy change is still waiting for approval.")
			}
			_ => Err("The change could not be verified. The next check will show whether it took effect."),
		}
	}
	pub fn new(identity: Option<String>, change: Option<Change>) -> Self {
		Self {
			identity,
			change: change.map(Box::new),
		}
	}
	pub fn change(&self) -> Option<&Change> {
		self.change.as_deref()
	}
}
#[cfg(test)]
mod tests {
	use super::*;
	use serde_json::json;
	#[test]
	fn policy_verification_requires_the_same_managed_room() {
		let before = Observation::new(
			Some("original".into()),
			Some(Change::Policy {
				from: RoomPolicy::Open,
				to: RoomPolicy::Private,
			}),
		);
		assert!(before.verify(&Observation::new(Some("original".into()), None)).is_ok());
		assert!(
			before
				.verify(&Observation::new(Some("replacement".into()), None))
				.is_err()
		);
		let error = before.verify(&before).unwrap_err();
		assert!(!error.contains("restored"));
		let repair = Observation::new(
			None,
			Some(Change::Manage {
				policy: RoomPolicy::Private,
				source: Management::Create,
			}),
		);
		assert!(
			repair
				.verify(&before)
				.unwrap_err()
				.contains("still waiting for approval")
		);
		assert!(
			Observation::new(Some("running".into()), Some(Change::Stop))
				.verify(&Observation::new(None, None))
				.is_ok()
		);
	}
	#[test]
	fn approval_never_reinterprets_a_conversation_as_a_listing() {
		let id = json!("same");
		let action = |source| {
			Observation::new(
				None,
				Some(Change::Manage {
					policy: RoomPolicy::Open,
					source,
				}),
			)
		};
		let reviewed = action(Management::Recover(serde_json::from_value(id.clone()).unwrap()));
		assert!(!reviewed.covers(&action(Management::Join(serde_json::from_value(id).unwrap()))));
		assert!(!reviewed.covers(&action(Management::Create)));
	}
}
