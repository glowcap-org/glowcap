use super::{
	super::{Kind, Watch, turn_link},
	Origin, PublicationRoutes, inspect,
};
use crate::bot::{config::SessionScope, engine::fixture, rooms::ConversationId};
use rooms_application::content::session::workspace::Intent;
use rooms_services::session::attached::Snapshot;
use serde_json::json;

#[tokio::test]
async fn a_reattached_room_keeps_its_provider_but_cannot_reuse_its_old_host() {
	let mut parts = fixture::parts("shared-room-reattached");
	parts.config.session_scope = SessionScope::Bot;
	std::fs::write(parts.scratch.join("session/hosting"), "").unwrap();
	let env = parts.env();
	let stem = "room";
	let origin = Origin {
		conversation: ConversationId::new(stem),
		kind: Kind::Room,
		direct_scope: None,
	};
	let watch = Watch::closed_for_test();
	let observe = |probe, connection| {
		let mut intent = Intent::empty();
		intent.conversations = serde_json::from_str(
			&json!([{
				"kind": "room", "id": stem, "directory": "d", "name": stem,
				"access": null, "seat": null, "reconnect": "requested", "standing": null, "draft": ""
			}])
			.to_string(),
		)
		.unwrap();
		let routes = PublicationRoutes::new(probe, connection, "8".repeat(64), Snapshot { revision: 1, intent });
		inspect(&env.shown_threads, &routes);
	};
	turn_link::shared_view(&env, watch.clone(), &origin, stem, None);
	turn_link::show(&env, turn_link::ready(&env, 0, 0).pop().unwrap()).await;
	let original = env.shown_threads.held.borrow()[0].handle;
	observe(1, original.connection);
	assert_eq!(env.shown_threads.held.borrow()[0].handle, original);

	// Both snapshots hold the same room. The waiting publication keeps its
	// provider watch when the attachment changes.
	turn_link::shared_view(&env, watch.clone(), &origin, stem, None);
	observe(2, original.connection + 1);
	assert!(env.shown_threads.held.borrow().is_empty());
	assert_eq!(env.shown_threads.retiring.borrow()[0].view.handle, original);
	let pending = turn_link::ready(&env, 0, 0).pop().unwrap();
	let current_watch = env.shown_threads.shared.borrow().watch_for(stem).unwrap();
	assert!(current_watch.reported.same_channel(&watch.reported));

	// The stand-in always acknowledges opens with its original generation.
	// Simulate a late acknowledgment against the newer observation.
	turn_link::show(&env, pending).await;
	assert!(env.shown_threads.held.borrow().is_empty());
}
