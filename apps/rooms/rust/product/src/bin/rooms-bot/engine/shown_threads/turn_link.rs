//! Link the same transcript from the conversation's session and its agent line.
use super::{Env, Handle, Kind, LineRef, Rooms};
use crate::bot::{
	engine::feed::Feed,
	ledger::{AgentLine, TurnId},
	rooms::ConversationId,
};

type Place<'a> = (TurnId, &'a ConversationId, Kind);

/// An existing session can show a new turn while it waits for the shared
/// provider. The turn keeps its original route when the provider is busy.
pub(in crate::bot::engine) async fn queued<R: Rooms>(env: &Env<'_, R>, place: Place<'_>, stem: &str, feed: &Feed) {
	let shown = env
		.shown_threads
		.held
		.borrow()
		.iter()
		.find(|one| one.stem == stem)
		.map(|one| one.handle);
	if let Some(shown) = shown
		&& let Some(line) = agent_line(env, place).await
	{
		link(env, place.0, feed, shown, Some(line)).await;
	}
}

pub(in crate::bot::engine) async fn running<R: Rooms>(env: &Env<'_, R>, place: Place<'_>, feed: &Feed, shown: Handle) {
	let line = agent_line(env, place).await;
	let (id, conversation, kind) = place;
	let posted = line.is_some();
	link(env, id, feed, shown, line).await;
	if posted && kind == Kind::Room {
		super::publish(env, shown, conversation).await;
	}
}

async fn link<R: Rooms>(env: &Env<'_, R>, id: TurnId, feed: &Feed, shown: Handle, line: Option<LineRef>) {
	let listed = env.shown_threads.held.borrow().iter().any(|one| {
		one.handle == shown
			&& one
				.thread
				.turns()
				.iter()
				.any(|turn| turn.act_link.as_deref() == Some(feed.link().link()))
	});
	if listed {
		return;
	}
	let asked = env.ledger.borrow().asked(id);
	feed.thread(env.rooms, shown).await;
	super::turn(env, shown, feed, (asked, line)).await;
}

/// A turn records the agent line only after that line has posted with a
/// number. The lookup stays in the conversation that owns the turn.
async fn agent_line<R: Rooms>(env: &Env<'_, R>, (id, conversation, _): Place<'_>) -> Option<LineRef> {
	let AgentLine::Posted { line, .. } = env.ledger.borrow().agent_line(id)?.clone() else {
		return None;
	};
	let nick = match env.rooms.own_nick(conversation).await {
		Ok(Some(nick)) => nick,
		Ok(None) => return None,
		Err(error) => {
			// tolerant: the turn can run with no listed agent line.
			env.store
				.log(&format!("turn {}: the agent line's sender is unknown: {error}", id.0));
			return None;
		}
	};
	let at = u64::try_from(crate::bot::stamp::since_epoch().as_millis()).ok()?;
	LineRef::new(line, nick, at).ok()
}
