//! One successful workspace inspection used to retire standing views.
use super::{ConversationId, Kind, Scope};
use rooms_application::content::session::workspace::Conversation;
use rooms_services::session::attached::Snapshot;

pub struct PublicationRoutes {
	probe: u64,
	connection: u64,
	grant: String,
	snapshot: Snapshot,
}

impl PublicationRoutes {
	pub(in crate::bot) fn new(probe: u64, connection: u64, grant: String, snapshot: Snapshot) -> Self {
		Self {
			probe,
			connection,
			grant,
			snapshot,
		}
	}

	pub(in crate::bot) fn probe(&self) -> u64 {
		self.probe
	}

	pub(in crate::bot) fn connection(&self) -> u64 {
		self.connection
	}

	/// Exact DM routes that are still installed in this probed snapshot.
	pub fn direct_scopes(&self) -> Vec<Scope> {
		Scope::held_directs(&self.grant, &self.snapshot)
	}

	pub fn departed(
		&self,
		admitted: u64,
		conversation: &ConversationId,
		kind: Kind,
		direct_scope: Option<&Scope>,
	) -> bool {
		if self.probe <= admitted {
			return false;
		}
		match kind {
			Kind::Room => !self.snapshot.intent.conversations.as_slice().iter().any(
				|row| matches!(row, Conversation::Room(room) if room.id.text().as_str() == Some(conversation.as_str())),
			),
			Kind::Direct => direct_scope.is_some_and(|scope| !scope.matches(&self.grant, &self.snapshot)),
			Kind::Other => false,
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use rooms_application::content::session::workspace::Intent;
	use serde_json::{Value, json};

	fn snapshot(conversations: &[Value]) -> Snapshot {
		let intent = Intent::decode(
			&json!({
				"version": 1,
				"directories": [{
					"id": "d", "access": "00000000000000010000000000000001",
					"name": "00000000000000020000000000000001",
					"source": "00000000000000030000000000000001",
					"inbox": "00000000000000040000000000000001",
					"home": true, "nick": "bot", "nickAllocation": "exact", "standing": null
				}],
				"conversations": conversations, "invitations": [], "active": null,
				"standing": "", "ignored": [], "keepHistory": false, "connection": "fastest",
				"archive": null, "archiveControl": null, "operators": [], "peering": []
			})
			.to_string(),
		)
		.unwrap();
		Snapshot { revision: 1, intent }
	}

	#[test]
	fn a_reseating_room_stands_and_only_a_later_inspection_can_retire_it() {
		let room = ConversationId::new("r");
		let unseated = json!({
			"kind": "room", "id": "r", "directory": "d", "name": "r",
			"access": null, "seat": null, "reconnect": "requested", "standing": null, "draft": ""
		});
		let observed = PublicationRoutes::new(2, 1, "8".repeat(64), snapshot(&[unseated]));
		assert!(!observed.departed(1, &room, Kind::Room, None));
		let left = PublicationRoutes::new(3, 1, "8".repeat(64), snapshot(&[]));
		assert!(left.departed(1, &room, Kind::Room, None));
		assert!(!left.departed(3, &room, Kind::Room, None));
	}

	#[test]
	fn a_direct_view_needs_the_exact_installed_inbox() {
		let conversation = ConversationId::new("dm");
		let grant = "8".repeat(64);
		let mut row = json!({
			"kind": "direct", "id": "dm", "directory": "d", "peer": "Ann",
			"source": "000000000000000b0000000000000001",
			"access": "00000000000000090000000000000001",
			"inbox": "000000000000000c0000000000000001",
			"introduction": {
				"access": "00000000000000010000000000000001",
				"name": "00000000000000020000000000000001",
				"callback": "00000000000000040000000000000001",
				"registration": "r1", "opening": "o"
			},
			"closed": false, "draft": ""
		});
		let initial = snapshot(&[row.clone()]);
		let original = Scope::held(&grant, conversation.as_str(), &initial).unwrap();
		let unchanged = PublicationRoutes::new(2, 1, grant.clone(), initial);
		assert!(!unchanged.departed(1, &conversation, Kind::Direct, Some(&original)));

		row["inbox"] = json!("000000000000000c0000000000000002");
		let replaced = snapshot(&[row.clone()]);
		let replacement = Scope::held(&grant, conversation.as_str(), &replaced).unwrap();
		let observed = PublicationRoutes::new(3, 1, grant.clone(), replaced);
		assert!(observed.departed(1, &conversation, Kind::Direct, Some(&original)));
		assert!(!observed.departed(2, &conversation, Kind::Direct, Some(&replacement)));
		assert!(!unchanged.departed(2, &conversation, Kind::Direct, Some(&replacement)));

		row["closed"] = json!(true);
		let closed = PublicationRoutes::new(4, 1, grant, snapshot(&[row]));
		assert!(closed.departed(3, &conversation, Kind::Direct, Some(&replacement)));
	}

	#[test]
	fn direct_scopes_include_only_open_installed_routes() {
		let grant = "8".repeat(64);
		let dm = |id: &str, access: Option<&str>, inbox: Option<&str>, closed: bool| {
			json!({
				"kind": "direct", "id": id, "directory": "d", "peer": "Ann",
				"source": "000000000000000b0000000000000001",
				"access": access,
				"inbox": inbox,
				"introduction": {
					"access": "00000000000000010000000000000001",
					"name": "00000000000000020000000000000001",
					"callback": "00000000000000040000000000000001",
					"registration": "r1", "opening": "o"
				},
				"closed": closed, "draft": ""
			})
		};
		let routes = PublicationRoutes::new(
			1,
			1,
			grant.clone(),
			snapshot(&[
				dm(
					"installed",
					Some("00000000000000090000000000000001"),
					Some("000000000000000c0000000000000001"),
					false,
				),
				dm("uninstalled", None, Some("000000000000000c0000000000000002"), false),
				dm("no-inbox", Some("00000000000000090000000000000003"), None, false),
				dm(
					"closed",
					Some("00000000000000090000000000000002"),
					Some("000000000000000c0000000000000004"),
					true,
				),
			]),
		);
		let scopes = routes.direct_scopes();
		assert_eq!(scopes.len(), 1);
		assert_eq!(scopes[0].conversation(), "installed");
		assert!(scopes[0].matches(&grant, &routes.snapshot));
	}
}
