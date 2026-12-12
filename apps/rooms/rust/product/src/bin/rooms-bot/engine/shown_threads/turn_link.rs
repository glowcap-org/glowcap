//! Link the same transcript from the conversation's session and its agent line.
use super::{Env, Handle, Kind, LineRef, Rooms, Shown};
use crate::bot::{
	engine::feed::Feed,
	ledger::{AgentLine, MAX_OPEN, TurnId},
	rooms::ConversationId,
};
use rooms_application::agents::thread::Asked;
use std::{collections::VecDeque, rc::Rc};

type Place<'a> = (TurnId, &'a ConversationId, Kind);
type Source = (Asked, Option<u64>);

pub(super) struct Job {
	id: TurnId,
	conversation: ConversationId,
	kind: Kind,
	feed: Rc<Feed>,
	source: Source,
}

/// The shown session sends one turn at a time so its history stays in order.
/// While a write settles, the same feed stays claimed even if its turn starts
/// or ends. A missed write leaves the agent line available to open the card.
#[derive(Default)]
pub(super) struct Pending {
	last: Option<Handle>,
	waiting: VecDeque<Job>,
	sending: bool,
}

/// An existing session can show a new turn while it waits for the shared
/// provider. The turn keeps its original route when the provider is busy.
pub(in crate::bot::engine) fn queued<R: Rooms>(env: &Env<'_, R>, place: Place<'_>, stem: &str, feed: &Rc<Feed>) {
	let shown = env
		.shown_threads
		.held
		.borrow()
		.iter()
		.find(|one| one.stem == stem)
		.map(|one| one.handle);
	if let Some(shown) = shown {
		let source = source(env, place.0);
		if source.1.is_some() {
			enqueue(&env.shown_threads, shown, place, feed, source);
		}
	}
}

pub(in crate::bot::engine) async fn running<R: Rooms>(
	env: &Env<'_, R>,
	place: Place<'_>,
	feed: &Rc<Feed>,
	shown: Handle,
) {
	let pending = env.shown_threads.held.borrow().iter().any(|one| {
		one.handle == shown
			&& (one.turn_links.last == Some(feed.handle())
				|| one.turn_links.sending
				|| !one.turn_links.waiting.is_empty())
	});
	let source = source(env, place.0);
	if pending {
		enqueue(&env.shown_threads, shown, place, feed, source);
	} else {
		publish(env, shown, place, feed, source).await;
	}
}

fn enqueue(shown: &Shown, handle: Handle, (id, conversation, kind): Place<'_>, feed: &Rc<Feed>, source: Source) {
	let mut held = shown.held.borrow_mut();
	if held.iter().map(|one| one.turn_links.waiting.len()).sum::<usize>() >= MAX_OPEN {
		return;
	}
	let Some(one) = held.iter_mut().find(|one| one.handle == handle) else {
		return;
	};
	let pending = &mut one.turn_links;
	if pending.last == Some(feed.handle()) {
		return;
	}
	pending.last = Some(feed.handle());
	pending.waiting.push_back(Job {
		id,
		conversation: conversation.clone(),
		kind,
		feed: feed.clone(),
		source,
	});
	shown.news.notify_one();
}

pub(super) fn ready(shown: &Shown, active: usize) -> Vec<(Handle, Job)> {
	shown
		.held
		.borrow_mut()
		.iter_mut()
		.filter(|one| !one.turn_links.sending)
		.filter_map(|one| {
			let job = one.turn_links.waiting.pop_front()?;
			one.turn_links.sending = true;
			Some((one.handle, job))
		})
		.take(MAX_OPEN.saturating_sub(active))
		.collect()
}

pub(super) async fn show<R: Rooms>(env: &Env<'_, R>, shown: Handle, turn: Job) {
	publish(
		env,
		shown,
		(turn.id, &turn.conversation, turn.kind),
		&turn.feed,
		turn.source,
	)
	.await;
	if let Some(one) = env
		.shown_threads
		.held
		.borrow_mut()
		.iter_mut()
		.find(|one| one.handle == shown)
	{
		one.turn_links.sending = false;
	}
}

fn source<R: Rooms>(env: &Env<'_, R>, id: TurnId) -> Source {
	let ledger = env.ledger.borrow();
	let line = match ledger.agent_line(id) {
		Some(AgentLine::Posted { line, .. }) => Some(*line),
		_ => None,
	};
	(ledger.asked(id), line)
}

async fn publish<R: Rooms>(env: &Env<'_, R>, shown: Handle, place: Place<'_>, feed: &Feed, (asked, number): Source) {
	let line = match number {
		Some(number) => agent_line(env, place, number).await,
		None => None,
	};
	let (_, conversation, kind) = place;
	let posted = line.is_some();
	link(env, feed, shown, (asked, line)).await;
	if posted && kind == Kind::Room {
		super::publish(env, shown, conversation).await;
	}
}

async fn link<R: Rooms>(env: &Env<'_, R>, feed: &Feed, shown: Handle, listing: (Asked, Option<LineRef>)) {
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
	feed.thread(env.rooms, shown).await;
	super::turn(env, shown, feed, listing).await;
}

/// A turn records the agent line only after that line has posted with a
/// number. The lookup stays in the conversation that owns the turn.
async fn agent_line<R: Rooms>(env: &Env<'_, R>, (id, conversation, _): Place<'_>, line: u64) -> Option<LineRef> {
	let nick = match super::within(super::HOSTING_DEADLINE, env.rooms.own_nick(conversation)).await {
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
