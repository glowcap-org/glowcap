//! The managed session's complete method and graph declaration.
use super::*;
use rooms_glowcap::client::direct::continuation::{REDEEMER, SENDER};

pub(in crate::session::managed) fn registration<P: Tasks + Deadline + Clone + 'static>(
	owner: Weak<State<P>>,
) -> Registration {
	Registration {
		schema: session::records::WORKSPACE.id,
		version: u32::from(session::VERSION),
		methods: [
			// Startup repeats both and neither does anything twice, so they
			// keep no receipt. A session with nothing to retire then opens
			// on a store that refuses new records, and its owner can delete.
			("initialize", Retry::Idempotent),
			("retire-host-registrations", Retry::Idempotent),
			("snapshot", Retry::ReadOnly),
			("addressed-snapshot", Retry::ReadOnly),
			("continue-workspace", Retry::Idempotent),
			("activity-reader", Retry::ReadOnly),
			("activity-file", Retry::ReadOnly),
			("activity-recipe", Retry::ReadOnly),
			("retain-incoming", Retry::Idempotent),
			("acquire-activity", Retry::Receipt),
			("resource-key", Retry::ReadOnly),
			("bridge-witnesses", Retry::ReadOnly),
			("submit-bridge", Retry::Idempotent),
			("bridge-reapplication", Retry::ReadOnly),
			("forget-bridge", Retry::Receipt),
			("check-inbox", Retry::ReadOnly),
			("observe-direct-connection", Retry::ReadOnly),
			("observe-archive-connection", Retry::ReadOnly),
			("record-inbox", Retry::ReadOnly),
			(super::super::continuation::VERB, Retry::Idempotent),
			(super::super::recovery_access::GRANT, Retry::ReadOnly),
			(
				rooms_glowcap::client::direct::continuation::RECOVERY_READER,
				Retry::ReadOnly,
			),
			(direct_thread::OWN, Retry::ReadOnly),
			(super::super::continuation::RECEIVE, Retry::Idempotent),
			(super::super::continuation::LOOKUP, Retry::ReadOnly),
			(super::super::continuation::HANDOFF, Retry::Idempotent),
			(SENDER, Retry::ReadOnly),
			(REDEEMER, Retry::ReadOnly),
			(rooms_application::direct::standing::READER, Retry::ReadOnly),
			(rooms_application::direct::standing::PUBLISH, Retry::Idempotent),
			(rooms_application::direct::standing::WITHDRAW, Retry::Idempotent),
			("retire-room-authority", Retry::Idempotent),
			("check-outgoing-line", Retry::ReadOnly),
			("accept-direct-introduction", Retry::Idempotent),
			("adopt-direct-route", Retry::Idempotent),
			("restore-custody", Retry::ReadOnly),
			("archive-reader", Retry::ReadOnly),
			("custody-recipe", Retry::ReadOnly),
			("direct-route", Retry::ReadOnly),
			("export-configuration", Retry::ReadOnly),
			("archive-issuer-reader", Retry::ReadOnly),
			("operations-reader", Retry::ReadOnly),
			("trace-snapshot", Retry::ReadOnly),
			("room-identity-reader", Retry::ReadOnly),
			(super::reads::ARRIVES_BESIDE, Retry::ReadOnly),
			("workspace-history-reader", Retry::ReadOnly),
			("history-reader", Retry::ReadOnly),
			("bridge-form-reader", Retry::ReadOnly),
			("room-members-reader", Retry::ReadOnly),
			("room-author-reader", Retry::ReadOnly),
			("file-reader", Retry::ReadOnly),
			("directory-reader", Retry::ReadOnly),
			("resynchronize-discovery", Retry::ReadOnly),
			("retry-membership", Retry::Idempotent),
			("check-discovery", Retry::ReadOnly),
			("discovery-selected", Retry::ReadOnly),
			("typing-sender", Retry::ReadOnly),
			("thread-publisher", Retry::ReadOnly),
			(rooms_glowcap::live::HOSTING, Retry::ReadOnly),
			(rooms_glowcap::live::FOLLOWING, Retry::ReadOnly),
			(rooms_glowcap::live::CALLING, Retry::ReadOnly),
			("signaling-route", Retry::ReadOnly),
			("signaling-selected", Retry::ReadOnly),
			("import", Retry::Idempotent),
			("room-membership-reader", Retry::ReadOnly),
			("room-membership-ready", Retry::ReadOnly),
			("join-listed-room", Retry::Idempotent),
			("acquire-workspace", Retry::Idempotent),
			("import-result", Retry::Idempotent),
			("acquire-result-workspace", Retry::Idempotent),
			("acquire-created-room", Retry::Idempotent),
			("release", Retry::Receipt),
			("replaceWorkspace", Retry::Receipt),
			// Command IDs, exact source and canonical intent select atomic
			// application receipts. A second endpoint sequence both duplicates
			// that custody and races independent membership and UI preparations.
			("command", Retry::Idempotent),
			// Upload receipts retain their exact live sources and original base.
			// A generic mutation receipt only captures durable input capabilities.
			("sendFiles", Retry::Idempotent),
			("refileLine", Retry::Idempotent),
			("effect-status", Retry::ReadOnly),
			(super::receipts::SETTLEMENT_STATUS, Retry::ReadOnly),
			("effect-inventory", Retry::ReadOnly),
			("effect-intent", Retry::ReadOnly),
			("effect-holder", Retry::ReadOnly),
			("held-effects", Retry::ReadOnly),
			("effect-adopted", Retry::ReadOnly),
			("resume-effect", Retry::Idempotent),
			// A retried release finds its receipt released, or evicted since, and
			// answers released either way.
			("release-effect", Retry::Idempotent),
			("effect-result", Retry::ReadOnly),
			("effect-reader", Retry::ReadOnly),
			("settle-effect", Retry::Idempotent),
			("inert-effects", Retry::ReadOnly),
			// A retried release finds its receipt released, or evicted since, and
			// answers released either way.
			("release-inert-effect", Retry::Idempotent),
			("settle-history-erasure", Retry::Idempotent),
			("retention-intent", Retry::ReadOnly),
		]
		.into_iter()
		.map(|(verb, retry)| Method {
			verb: verb.into(),
			retry,
		})
		.collect(),
		graph: Some(graph(vec![
			"room-author-reader".into(),
			"typing-sender".into(),
			"thread-publisher".into(),
			SENDER.into(),
			REDEEMER.into(),
			rooms_application::direct::standing::READER.into(),
			"signaling-route".into(),
			"effect-intent".into(),
			"effect-holder".into(),
			"effect-adopted".into(),
			"effect-status".into(),
			"acquire-result-workspace".into(),
		])),
		content: Box::new(SessionContent(owner)),
	}
}
fn graph(requirement_verbs: Vec<String>) -> Graph {
	Graph {
		requirement_verbs,
		schemas: session::records::SCHEMAS
			.iter()
			.map(|schema| PageSchema {
				id: schema.id,
				version: schema.version,
			})
			.collect(),
		max_pages: session::records::MAX_PAGES - 1,
		max_payload_bytes: custody::MAX_AUTHORITY_BYTES,
		max_edges: session::records::MAX_PAGES * 2
			+ custody::MAX_CUSTODY_FIELDS
			+ custody::MAX_EFFECTS * (1 + custody::MAX_TARGET_FIELDS + custody::MAX_RESULT_FIELDS),
	}
}

// Only an isolated attachment to a stopped store installs this reader.
// It cannot start a lifetime, resume work or restore a foreign reference.
#[cfg(not(target_arch = "wasm32"))]
pub(in crate::session::managed) fn inspection() -> Registration {
	struct Inspection;
	impl Content for Inspection {
		fn requirement(&self, _: Invocation<'_>) -> Result<Requirement> {
			Requirement::new(&[Permission::ManageCustody.key()], &[])
		}
		fn invoke(&self, _: &mut Call<'_>, input: Invocation<'_>) -> Result<Argument> {
			let record = records::stopped(input)?;
			for receipt in record.effects.as_slice() {
				if effects::keeps_place(receipt) {
					return Ok("pending".into());
				}
				// Local selection is cleared at departure admission. Only a committed
				// departure receipt confirms that the room acknowledged it.
				if !matches!(receipt.outcome, custody::Outcome::Committed { .. })
					&& matches!(receipt.targets.as_slice(), [custody::RetainedField::RoomSeat(_)])
					&& original_text(text_of(&receipt.canonical_intent)?)
						.and_then(|args| dispatch(&args))
						.is_ok_and(|effect| effect.retires_membership())
				{
					return Ok("departure".into());
				}
			}
			let held = record.intent.conversations.as_slice().iter().any(|row| {
				let workspace::Conversation::Room(room) = row else {
					return false;
				};
				room.requests_membership() || room.control.is_some()
			});
			Ok(if held { "held" } else { "clear" }.into())
		}
	}
	Registration {
		schema: session::records::WORKSPACE.id,
		version: u32::from(session::VERSION),
		methods: vec![Method {
			verb: "inspect-release".into(),
			retry: Retry::ReadOnly,
		}],
		graph: Some(graph(vec![])),
		content: Box::new(Inspection),
	}
}
