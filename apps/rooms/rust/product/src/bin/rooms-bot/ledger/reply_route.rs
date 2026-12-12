//! A continued turn keeps its original work and moves only final delivery.
use super::{FILE, Ledger, MAX_OPEN, Phase, TurnId};
use crate::bot::{
	direct_context::Speech,
	error::Error,
	rooms::{Kind, Scope},
};
use std::collections::BTreeMap;

pub(super) fn validate(
	routes: &BTreeMap<TurnId, Scope>,
	origins: &BTreeMap<TurnId, Speech>,
	rows: &BTreeMap<TurnId, Phase>,
) -> Result<(), Error> {
	if routes.len() > MAX_OPEN
		|| routes.iter().any(|(id, route)| {
			!matches!(rows.get(id), Some(Phase::Running { .. } | Phase::Sending { .. }))
				|| !origins.get(id).is_some_and(|speech| replacement(&speech.scope, route))
		}) {
		return Err(Error::unreadable(
			FILE,
			"a replacement reply route does not belong to an open direct turn",
		));
	}
	Ok(())
}

fn replacement(origin: &Scope, route: &Scope) -> bool {
	origin.kind() == Kind::Direct && route.kind() == Kind::Direct && route.valid() && origin.same_grant(route)
}

impl Ledger {
	pub fn reply_route(&self, id: TurnId) -> Option<&Scope> {
		self.reply_routes.get(&id)
	}

	/// Bind the final reply before acknowledging a live turn transfer. A
	/// write that may have landed retains the candidate in memory. If it is
	/// still uncertain, the owner must stop dispatching acts until it settles
	/// or the live turn retires.
	pub fn bind_reply_route(
		&mut self,
		store: &crate::bot::store::Store,
		id: TurnId,
		route: Scope,
	) -> Result<(), Error> {
		self.commit(store, |next| {
			if !matches!(next.phase(id), Some(Phase::Running { called_off: false, .. }))
				|| !next
					.private_speech(id)
					.is_some_and(|speech| replacement(&speech.scope, &route))
			{
				return Err(Self::invariant(
					"a replacement reply route requires a running direct turn under the same posting grant",
				));
			}
			next.reply_routes.insert(id, route);
			Ok(())
		})?;
		self.durable(store)
	}
}

#[cfg(test)]
mod tests {
	use super::super::{
		Content, Slot,
		tests::{asked, fresh, part},
	};
	use super::*;
	use crate::bot::rooms::{Does, LineLinks, Spot};
	use serde_json::json;

	fn scope(conversation: &str, grant: &str) -> Scope {
		serde_json::from_value(json!({
			"kind": "direct", "grant": grant.repeat(64), "conversation": conversation, "target": "a".repeat(64),
		}))
		.unwrap()
	}

	#[test]
	fn a_continued_turn_recovers_its_final_destination_without_rewriting_the_old_line() {
		let (_dir, store, mut ledger) = fresh("continued-reply");
		let id = ledger.begin(&store, asked(&[1])).unwrap();
		let original = scope("c1", "1");
		let next = scope("replacement", "1");
		ledger
			.bind_private(&store, id, Speech::bound(original.clone()))
			.unwrap();
		ledger
			.begin_agent_line(&store, id, "agent-line".into(), LineLinks::default(), Spot::default())
			.unwrap();
		assert!(ledger.bind_reply_route(&store, id, scope("foreign", "2")).is_err());
		ledger.bind_reply_route(&store, id, next.clone()).unwrap();
		let mut ledger = Ledger::load(&store).unwrap().unwrap();
		assert_eq!(ledger.scope(id), Some(&original));
		assert_eq!(ledger.reply_route(id), Some(&next));
		let agent = ledger.in_flight(id).unwrap();
		assert_eq!(agent.slot, Slot::Agent);
		assert_eq!(agent.conversation.as_str(), "c1");
		ledger.part_sent(&store, id, Some(23)).unwrap();
		ledger
			.answer(&store, id, Content::Answer, vec![part("final-reply", "red")])
			.unwrap();
		assert!(ledger.bind_reply_route(&store, id, scope("too-late", "1")).is_err());
		let mut ledger = Ledger::load(&store).unwrap().unwrap();
		let reply = ledger.in_flight(id).unwrap();
		assert_eq!(reply.slot, Slot::Reply);
		assert_eq!(reply.conversation.as_str(), "replacement");
		assert_eq!(reply.does, Does::plain());
		ledger.part_sent(&store, id, None).unwrap();
		ledger.done(&store, id).unwrap();
		assert!(Ledger::load(&store).unwrap().unwrap().reply_route(id).is_none());
	}
}
