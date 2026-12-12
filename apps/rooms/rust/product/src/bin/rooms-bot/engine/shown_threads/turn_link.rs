//! Publish a conversation's agent session links independently of its provider.
use super::{Env, Handle, Kind, LineRef, Origin, Rooms, Shown, Watch};
use crate::bot::{
	engine::feed::Feed,
	ledger::{AgentLine, MAX_OPEN, TurnId},
	rooms::ConversationId,
};
use rooms_application::agents::thread::Asked;
use std::{
	collections::{BTreeMap, VecDeque},
	rc::Rc,
};

type Place<'a> = (TurnId, &'a ConversationId, Kind);
type Source = (Asked, Option<u64>);

pub(super) struct Turn {
	id: TurnId,
	conversation: ConversationId,
	kind: Kind,
	feed: Rc<Feed>,
	source: Source,
}

pub(super) enum Job {
	Open(View),
	List(Handle, Turn),
	Reseat(Handle, ConversationId),
}

pub(super) struct View {
	origin: Origin,
	stem: String,
	turn: Option<Turn>,
}

#[derive(Default)]
pub(super) struct Shared {
	watch: Option<Watch>,
	waiting: VecDeque<View>,
	active: BTreeMap<String, Opening>,
}

struct Opening {
	turn: Option<Handle>,
	retired: bool,
}

impl Shared {
	fn busy(&self, stem: &str) -> bool {
		self.active.contains_key(stem) || self.waiting.iter().any(|view| view.stem == stem)
	}

	pub(super) fn watch_for(&self, stem: &str) -> Option<Watch> {
		self.active.get(stem).filter(|active| !active.retired)?;
		self.watch.clone()
	}

	pub(super) fn forget(&mut self, stem: &str) {
		self.waiting.retain(|view| view.stem != stem);
		if let Some(active) = self.active.get_mut(stem) {
			active.retired = true;
		}
	}
}

/// The shown session sends one turn at a time so its history stays in order.
/// While a write settles, the same feed stays claimed even if its turn starts
/// or ends. A missed write leaves the agent line available to open the card.
#[derive(Default)]
pub(super) struct Pending {
	last: Option<Handle>,
	waiting: VecDeque<Turn>,
	/// Repeated seat changes require a single read of the current seat.
	reseat: bool,
	sending: bool,
}

/// An existing session can show a new turn while it waits for the shared
/// provider. The turn keeps its original route when the provider is busy.
pub(in crate::bot::engine) fn queued<R: Rooms>(env: &Env<'_, R>, place: Place<'_>, stem: &str, feed: &Rc<Feed>) {
	// A view being opened by an earlier turn must list that turn first.
	if env.shown_threads.shared.borrow().busy(stem) {
		return;
	}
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
	publish(env, shown, place, feed, source(env, place.0)).await;
}

/// Bind the current worker's watch now. The publisher can open the room
/// view later, without holding up the worker or replacing it with an old watch.
pub(in crate::bot::engine) fn shared_view<R: Rooms>(
	env: &Env<'_, R>,
	watch: Watch,
	origin: &Origin,
	stem: &str,
	turn: Option<(TurnId, &Rc<Feed>)>,
) {
	let shown = &env.shown_threads;
	let mut shared = shown.shared.borrow_mut();
	shared.watch = Some(watch.clone());
	shown.update_shared_watch(&watch);
	let held = shown.held.borrow();
	if !admit_view(&held, &mut shared, stem) {
		return;
	}
	let turn = turn.and_then(|(id, feed)| {
		let handle = feed.handle();
		let listed = held
			.iter()
			.any(|one| one.stem == stem && one.turn_links.last == Some(handle))
			|| shared
				.active
				.get(stem)
				.is_some_and(|active| active.turn == Some(handle))
			|| shared
				.waiting
				.iter()
				.any(|view| view.turn.as_ref().is_some_and(|turn| turn.feed.handle() == handle));
		(!listed).then(|| Turn {
			id,
			conversation: origin.conversation.clone(),
			kind: origin.kind,
			feed: feed.clone(),
			source: source(env, id),
		})
	});
	shared.waiting.push_back(View {
		origin: origin.clone(),
		stem: stem.to_owned(),
		turn,
	});
	shown.news.notify_one();
}

fn waiting_count(held: &[super::One], shared: &Shared) -> usize {
	shared.waiting.len() + held.iter().map(|one| one.turn_links.waiting.len()).sum::<usize>()
}

/// A runnable first view can use the place of a later card already waiting
/// behind an in-flight view. Keep the oldest waiting card for that stem,
/// and leave the displaced card accessible from its agent line.
fn admit_view(held: &[super::One], shared: &mut Shared, stem: &str) -> bool {
	if waiting_count(held, shared) < MAX_OPEN {
		return true;
	}
	if shared.busy(stem) || held.iter().any(|one| one.stem == stem && one.turn_links.sending) {
		return false;
	}
	let displaced = shared
		.waiting
		.iter()
		.enumerate()
		.rfind(|(at, view)| {
			(shared.active.contains_key(&view.stem)
				|| held.iter().any(|one| one.stem == view.stem && one.turn_links.sending))
				&& shared.waiting.iter().take(*at).any(|earlier| earlier.stem == view.stem)
		})
		.map(|(at, _)| at);
	displaced.and_then(|at| shared.waiting.remove(at)).is_some()
}

fn enqueue(shown: &Shown, handle: Handle, (id, conversation, kind): Place<'_>, feed: &Rc<Feed>, source: Source) {
	let mut held = shown.held.borrow_mut();
	if waiting_count(&held, &shown.shared.borrow()) >= MAX_OPEN {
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
	pending.waiting.push_back(Turn {
		id,
		conversation: conversation.clone(),
		kind,
		feed: feed.clone(),
		source,
	});
	shown.news.notify_one();
}

/// Rebind each affected watch through its current seat. One pending flag
/// follows each shown room, even while its earlier publication is in flight.
pub(super) fn reseated(shown: &Shown, changed: &[ConversationId]) {
	for one in shown.held.borrow_mut().iter_mut() {
		if one.origin.kind == Kind::Room && one.publication.is_some() && changed.contains(&one.origin.conversation) {
			one.turn_links.reseat = true;
		}
	}
}

pub(super) fn ready(shown: &Shown, active: usize) -> Vec<Job> {
	let slots = MAX_OPEN.saturating_sub(active);
	let mut held = shown.held.borrow_mut();
	let mut shared = shown.shared.borrow_mut();
	let mut ready: Vec<_> = held
		.iter_mut()
		.filter(|one| !one.turn_links.sending && !shared.active.contains_key(&one.stem))
		.filter_map(|one| {
			let job = if std::mem::take(&mut one.turn_links.reseat) {
				Job::Reseat(one.handle, one.origin.conversation.clone())
			} else {
				Job::List(one.handle, one.turn_links.waiting.pop_front()?)
			};
			one.turn_links.sending = true;
			Some(job)
		})
		.take(slots)
		.collect();
	while ready.len() < slots {
		let Some(at) = shared.waiting.iter().position(|view| {
			!shared.active.contains_key(&view.stem)
				&& !held.iter().any(|one| one.stem == view.stem && one.turn_links.sending)
		}) else {
			break;
		};
		let Some(view) = shared.waiting.remove(at) else { break };
		shared.active.insert(
			view.stem.clone(),
			Opening {
				turn: view.turn.as_ref().map(|turn| turn.feed.handle()),
				retired: false,
			},
		);
		ready.push(Job::Open(view));
	}
	ready
}

pub(super) fn retirement_ready(one: &super::One, shared: &Shared) -> bool {
	!one.turn_links.sending && shared.active.get(&one.stem).is_none_or(|job| !job.retired)
}

pub(super) async fn show<R: Rooms>(env: &Env<'_, R>, job: Job) {
	let shown = match job {
		Job::Open(view) => {
			let View { origin, stem, turn } = view;
			let shown = super::show(env, None, origin, &stem).await;
			let current = env.shown_threads.shared.borrow().watch_for(&stem).is_some();
			if let Some(shown) = shown
				&& let Some(turn) = turn
				&& current
			{
				list(env, shown, turn).await;
			}
			env.shown_threads.shared.borrow_mut().active.remove(&stem);
			return;
		}
		Job::List(shown, turn) => {
			list(env, shown, turn).await;
			shown
		}
		Job::Reseat(shown, conversation) => {
			super::publish(env, shown, &conversation).await;
			shown
		}
	};
	let mut held = env.shown_threads.held.borrow_mut();
	let mut retiring = env.shown_threads.retiring.borrow_mut();
	if let Some(one) = held
		.iter_mut()
		.chain(retiring.iter_mut())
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

async fn list<R: Rooms>(env: &Env<'_, R>, shown: Handle, turn: Turn) {
	publish(
		env,
		shown,
		(turn.id, &turn.conversation, turn.kind),
		&turn.feed,
		turn.source,
	)
	.await;
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn a_stalled_conversations_newest_card_leaves_room_for_an_unrelated_view() {
		let mut shared = Shared::default();
		let room = "busy-room";
		shared.active.insert(
			room.into(),
			Opening {
				turn: None,
				retired: false,
			},
		);
		for at in 0..MAX_OPEN {
			shared.waiting.push_back(View {
				origin: Origin {
					conversation: ConversationId::new(format!("waiting-{at}")),
					kind: Kind::Room,
					direct_scope: None,
				},
				stem: room.into(),
				turn: None,
			});
		}

		assert!(!admit_view(&[], &mut shared, room));
		assert!(admit_view(&[], &mut shared, "ready-room"));
		assert_eq!(shared.waiting.len(), MAX_OPEN - 1);
		assert_eq!(
			shared.waiting.front().unwrap().origin.conversation.as_str(),
			"waiting-0"
		);
		assert_eq!(
			shared.waiting.back().unwrap().origin.conversation.as_str(),
			format!("waiting-{}", MAX_OPEN - 2)
		);
	}
}
