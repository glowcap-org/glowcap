//! Stable identity of one posting grant and its exact room seat or direct route.
//! Coordinates can check an already held authority. They cannot recreate it.
use rooms_application::{
	content::session::{
		custody::{DirectAccess, DirectInbox, FieldKey},
		workspace::{Conversation, Direct, Directory, FIRST_RECIPROCAL, reciprocal_key},
	},
	fields::lower_hex,
};
use rooms_services::session::attached::Snapshot;
use serde::{Deserialize, Serialize};
use serde_json::json;
use sha2::{Digest, Sha256};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Scope {
	kind: super::Kind,
	grant: String,
	conversation: String,
	target: String,
	/// Exact receiving callback. It gates live work without changing the
	/// directory for files already kept under this grant and conversation.
	#[serde(default, skip_serializing_if = "Option::is_none")]
	direct_inbox: Option<FieldKey<DirectInbox>>,
}

impl Scope {
	pub fn holds_grant(&self, grant: &str) -> bool {
		self.grant == grant
	}

	pub fn same_grant(&self, other: &Self) -> bool {
		self.holds_grant(&other.grant)
	}
	pub fn valid(&self) -> bool {
		let digest = |s: &str| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit());
		self.kind != super::Kind::Other
			&& digest(&self.target)
			&& digest(&self.grant)
			&& self.conversation.len() <= rooms_application::archive::MAX_CONVERSATION_BYTES
	}

	/// Scope of the saved work and reminder inventory. Live delivery still
	/// compares the installed callback through the full Scope.
	pub fn same_saved_place(&self, other: &Self) -> bool {
		self.kind == other.kind
			&& self.same_grant(other)
			&& self.conversation == other.conversation
			&& self.target == other.target
	}

	pub fn storage_fingerprint(&self) -> String {
		let mut digest = Sha256::new();
		digest.update(self.grant.as_bytes());
		digest.update([0]);
		digest.update(self.target.as_bytes());
		digest.update([0]);
		digest.update(self.conversation.as_bytes());
		lower_hex(&digest.finalize())
	}

	pub fn kind(&self) -> super::Kind {
		self.kind
	}

	pub fn conversation(&self) -> &str {
		&self.conversation
	}

	pub fn matches(&self, grant: &str, snapshot: &Snapshot) -> bool {
		Self::held(grant, self.conversation(), snapshot).as_ref() == Some(self)
	}

	/// The exact outbound capability can acquire its first receiving callback.
	/// An installed callback must still match exactly.
	pub fn same_posting_route(&self, current: &Self) -> bool {
		self.same_saved_place(current)
			&& self
				.direct_inbox
				.is_none_or(|inbox| current.direct_inbox == Some(inbox))
	}

	pub fn matches_posting_route(&self, grant: &str, snapshot: &Snapshot) -> bool {
		Self::held(grant, self.conversation(), snapshot).is_some_and(|scope| self.same_posting_route(&scope))
	}

	pub fn held(grant: &str, conversation: &str, view: &Snapshot) -> Option<Self> {
		Self::direct_or_room(grant, conversation, view, false)
	}

	/// Every installed direct route held by this grant, built in one pass over
	/// conversations and an index of the snapshot's directories.
	pub fn held_directs(grant: &str, view: &Snapshot) -> Vec<Self> {
		let directories: std::collections::BTreeMap<_, _> = view
			.intent
			.directories
			.as_slice()
			.iter()
			.filter_map(|row| Some((row.id.text().as_str()?.to_owned(), row)))
			.collect();
		view.intent
			.conversations
			.as_slice()
			.iter()
			.filter_map(|conversation| {
				let Conversation::Direct(dm) = conversation else {
					return None;
				};
				dm.inbox?;
				let directory = directories.get(dm.directory.text().as_str()?)?;
				Self::from_direct(grant, dm, directory, false)
			})
			.collect()
	}

	/// An uninstalled first return route identifies a pending receiver. This
	/// comparison never authorizes a send. Only held() observes real custody.
	pub fn opening(grant: &str, conversation: &str, view: &Snapshot) -> Option<Self> {
		Self::direct_or_room(grant, conversation, view, true)
	}

	fn direct_or_room(grant: &str, conversation: &str, view: &Snapshot, opening: bool) -> Option<Self> {
		let row = view
			.intent
			.conversations
			.as_slice()
			.iter()
			.find(|row| row.id().text().as_str() == Some(conversation))?;
		let directory_id = match row {
			Conversation::Room(room) => &room.directory,
			Conversation::Direct(dm) => &dm.directory,
		};
		let directory = view
			.intent
			.directories
			.as_slice()
			.iter()
			.find(|candidate| &candidate.id == directory_id)?;
		match row {
			Conversation::Direct(dm) => Self::from_direct(grant, dm, directory, opening),
			Conversation::Room(room) => {
				if opening {
					return None;
				}
				let target = json!([
					"room",
					room.source,
					room.inbox,
					room.access,
					room.accepted,
					room.public_entry,
					room.publication,
					room.seat?
				]);
				Some(Self::new(
					grant,
					super::Kind::Room,
					conversation,
					directory,
					target,
					None,
				))
			}
		}
	}

	fn from_direct(grant: &str, dm: &Direct, directory: &Directory, opening: bool) -> Option<Self> {
		let key: FieldKey<DirectAccess> = if opening {
			if dm.closed || dm.introduction.is_none() || dm.access.is_some() {
				return None;
			}
			reciprocal_key(dm.inbox?, FIRST_RECIPROCAL)
		} else {
			dm.installed_access()?
		};
		// The route alone names the bot's saved files. The name the introduction
		// went out under is no part of it.
		let introduction = dm.introduction.as_ref().map(|introduction| {
			json!({
				"access": introduction.access,
				"name": introduction.name,
				"callback": introduction.callback,
				"registration": introduction.registration,
				"opening": introduction.opening,
			})
		});
		let target = json!(["direct", dm.peer, dm.source, introduction, key]);
		Some(Self::new(
			grant,
			super::Kind::Direct,
			dm.id.text().as_str()?,
			directory,
			target,
			dm.inbox,
		))
	}

	fn new(
		grant: &str,
		kind: super::Kind,
		conversation: &str,
		directory: &Directory,
		target: serde_json::Value,
		direct_inbox: Option<FieldKey<DirectInbox>>,
	) -> Self {
		let target = json!([directory.id, directory.access, directory.source, target]);
		Self {
			kind,
			grant: grant.into(),
			conversation: conversation.into(),
			target: lower_hex(&Sha256::digest(target.to_string().as_bytes())),
			direct_inbox,
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::{rooms::ConversationId, store};
	use rooms_application::content::session::workspace::Intent;
	use serde_json::json;

	fn key(slot: u64, generation: u64) -> String {
		format!("{slot:016x}{generation:016x}")
	}

	fn snapshot(inbox: Option<(u64, u64)>, access: Option<(u64, u64)>) -> Snapshot {
		let coordinate = |key: Option<(u64, u64)>| key.map(|(slot, generation)| self::key(slot, generation));
		let intent = Intent::decode(
			&json!({
				"version": 1,
				"directories": [{
					"id": "d", "access": key(1, 1), "name": key(2, 1),
					"source": key(3, 1), "inbox": key(4, 1), "home": true,
					"nick": "bot", "nickAllocation": "exact", "standing": null
				}],
				"conversations": [{
					"kind": "direct", "id": "dm", "directory": "d", "peer": "Ann",
					"source": key(11, 1), "access": coordinate(access), "inbox": coordinate(inbox),
					"introduction": {
						"access": key(1, 1), "name": key(2, 1), "callback": key(4, 1),
						"registration": "r1", "nick": "bot", "opening": "o"
					},
					"closed": false, "draft": ""
				}],
				"invitations": [], "active": null, "standing": "", "ignored": [],
				"keepHistory": false, "connection": "fastest", "archive": null,
				"archiveControl": null, "operators": [], "peering": []
			})
			.to_string(),
		)
		.unwrap();
		Snapshot { revision: 1, intent }
	}

	#[test]
	fn replacing_only_the_direct_callback_changes_authority_but_keeps_work_files() {
		let grant = "8".repeat(64);
		let before = snapshot(Some((12, 4)), Some((9, 1)));
		let after = snapshot(Some((12, 5)), Some((9, 1)));
		let original = Scope::held(&grant, "dm", &before).unwrap();
		let replacement = Scope::held(&grant, "dm", &after).unwrap();
		assert_ne!(original, replacement);
		assert!(!original.matches(&grant, &after));
		assert!(!original.matches_posting_route(&grant, &after));
		assert!(replacement.matches(&grant, &after));
		assert_eq!(original.storage_fingerprint(), replacement.storage_fingerprint());
		let conversation = ConversationId::new("dm");
		assert_eq!(
			store::data_stem(&conversation, Some(&original)),
			store::data_stem(&conversation, Some(&replacement))
		);
		// Independently calculated from the pre-inbox Scope target for this fixture.
		assert_eq!(
			store::data_stem(&conversation, Some(&replacement)),
			"dm.dm.62b534458568986b18d66a67c80954fe3b95b98451a244424e4b2f9302376b2a"
		);
	}

	#[test]
	fn installing_a_receiving_callback_preserves_only_the_same_posting_route() {
		let grant = "8".repeat(64);
		let opening = snapshot(None, Some((9, 1)));
		let installed = snapshot(Some((12, 4)), Some((9, 1)));
		let scope = Scope::held(&grant, "dm", &opening).unwrap();
		assert!(scope.matches_posting_route(&grant, &installed));
		assert!(!scope.matches(&grant, &installed));
		assert!(!scope.matches_posting_route(&grant, &snapshot(Some((12, 4)), Some((9, 2)))));
		assert!(!scope.matches_posting_route(&"9".repeat(64), &installed));
	}

	#[test]
	fn a_saved_scope_without_callback_identity_keeps_its_namespace_but_not_live_authority() {
		let grant = "8".repeat(64);
		let view = snapshot(Some((12, 4)), Some((9, 1)));
		let current = Scope::held(&grant, "dm", &view).unwrap();
		let mut saved = serde_json::to_value(&current).unwrap();
		assert!(saved.as_object_mut().unwrap().remove("direct_inbox").is_some());
		let prior: Scope = serde_json::from_value(saved).unwrap();
		assert_ne!(prior, current);
		assert!(!prior.matches(&grant, &view));
		assert_eq!(prior.storage_fingerprint(), current.storage_fingerprint());
	}

	#[test]
	fn the_first_reciprocal_route_normalizes_to_its_exact_opening_callback() {
		let grant = "8".repeat(64);
		let opening = Scope::opening(&grant, "dm", &snapshot(Some((12, 4)), None)).unwrap();
		// reciprocal_key retains the inbox slot and uses FIRST_RECIPROCAL as generation.
		let installed = snapshot(Some((12, 4)), Some((12, 1)));
		let held = Scope::held(&grant, "dm", &installed).unwrap();
		assert_eq!(opening, held);
		assert!(Scope::opening(&grant, "dm", &installed).is_none());
		assert!(!opening.matches(&grant, &snapshot(Some((12, 5)), Some((12, 1)))));
		assert!(Scope::opening(&grant, "dm", &snapshot(None, None)).is_none());
		let outgoing_only = Scope::held(&grant, "dm", &snapshot(None, Some((12, 1)))).unwrap();
		assert_ne!(held, outgoing_only);
	}
}
