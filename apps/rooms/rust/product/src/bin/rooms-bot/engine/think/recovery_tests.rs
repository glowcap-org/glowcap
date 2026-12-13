use super::*;
use crate::bot::{
	classify::{Seq, Trigger},
	direct_context::Speech,
	engine::fixture,
	ledger::Slot,
	rooms::{Cursor, Does, Kind, LineLinks, Scope, Spot},
};

fn scope(conversation: &str, target: &str) -> serde_json::Result<Scope> {
	serde_json::from_value(serde_json::json!({
		"kind": "direct",
		"grant": "1".repeat(64),
		"conversation": conversation,
		"target": target.repeat(64),
	}))
}

#[tokio::test]
async fn an_interrupted_continued_dm_saves_a_failure_for_its_exact_replacement() {
	let parts = fixture::parts("bot-continued-dm-interrupted");
	crate::bot::identity::seed(&parts.store).unwrap();
	let env = parts.env();
	let original = scope("original", "a").unwrap();
	let replacement = scope("replacement", "b").unwrap();
	let id = {
		let mut ledger = env.ledger.borrow_mut();
		let id = ledger
			.begin(
				&parts.store,
				Asked {
					conversation: ConversationId::new("original"),
					kind: Kind::Direct,
					triggers: vec![Trigger {
						thread: Default::default(),
						opening_until: None,
						scope: Some(original.clone()),
						seq: Seq(1),
						event: Cursor::new("e1").unwrap(),
						line: "l1".into(),
						said: None,
						from: None,
						text: "a private request".into(),
						files: Vec::new(),
					}],
				},
			)
			.unwrap();
		ledger.bind_private(&parts.store, id, Speech::bound(original)).unwrap();
		ledger
			.begin_agent_line(
				&parts.store,
				id,
				"original-card".into(),
				LineLinks::default(),
				Spot::default(),
			)
			.unwrap();
		ledger.part_sent(&parts.store, id, Some(7)).unwrap();
		ledger.start_run(&parts.store, id, 0).unwrap();
		ledger.bind_reply_route(&parts.store, id, replacement.clone()).unwrap();
		id
	};
	*env.ledger.borrow_mut() = Ledger::load(&parts.store).unwrap().unwrap();
	let (_shutdown, mut stop) = watch::channel(false);
	assert_eq!(run(&env, id, &mut stop).await.unwrap(), Step::Deliver);

	let saved = Ledger::load(&parts.store).unwrap().unwrap();
	assert!(matches!(
		saved.phase(id),
		Some(Phase::Sending {
			content: Content::Failure,
			..
		})
	));
	assert_eq!(saved.reply_route(id), Some(&replacement));
	let reply = saved.in_flight(id).unwrap();
	assert_eq!(reply.slot, Slot::Reply);
	assert_eq!(reply.conversation.as_str(), "replacement");
	assert_eq!(reply.does, Does::plain());
	assert_eq!(
		reply.text,
		"I could not answer that: the continued turn was interrupted. Send your request again here."
	);
}
