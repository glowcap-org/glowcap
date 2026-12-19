//! Publish a conversation's agent session links independently of its provider.
use super::{Env, Handle, Kind, LineRef, Origin, Rooms, Shown, Watch};
use crate::bot::{
	engine::feed::Feed,
	ledger::{MAX_OPEN, TurnId},
	rooms::{ConversationId, PublicationRoutes},
};
use rooms_application::agents::thread::Asked;
use std::{
	collections::{BTreeMap, VecDeque},
	rc::{Rc, Weak},
};
use tokio::sync::watch;
mod agent_line;
mod view_budget;
pub(in crate::bot::engine) use agent_line::settle_line;
use agent_line::{AgentNumber, Source, source};
pub(super) use view_budget::{Disposition, open_standing, retire};
pub(in crate::bot::engine) use view_budget::{host_transcript, withdraw_unlinked};

type Place<'a> = (TurnId, &'a ConversationId, Kind);
pub(super) struct Turn {
	id: TurnId,
	conversation: ConversationId,
	kind: Kind,
	feed: Rc<Feed>,
	source: Source,
	publication: Rc<watch::Sender<()>>,
}

pub(super) enum Job {
	Offer(View),
	RetryDirect(Handle),
	Open(View, Option<Box<super::One>>),
	List(Handle, Turn),
	Reseat(Handle, ConversationId),
	RetryRetirement(Handle, Disposition),
}

pub(super) struct View {
	origin: Origin,
	admitted: u64,
	stem: String,
	turn: Option<Turn>,
}

#[derive(Default)]
pub(super) struct Shared {
	offers: VecDeque<View>,
	last_offer: Option<String>,
	next_rotation: Option<tokio::time::Instant>,
	watch: Option<Watch>,
	waiting: VecDeque<View>,
	active: BTreeMap<String, Opening>,
	unconfirmed: view_budget::Unconfirmed,
}

struct Opening {
	origin: Origin,
	admitted: u64,
	turn: Option<(Handle, Weak<watch::Sender<()>>)>,
	retired: bool,
}

impl Opening {
	fn retire(&mut self) {
		self.retired = true;
		if let Some(done) = self.turn.as_ref().and_then(|(_, done)| done.upgrade()) {
			done.send_replace(());
		}
	}
}

impl Shared {
	fn busy(&self, stem: &str) -> bool {
		self.active.contains_key(stem) || self.waiting.iter().any(|view| view.stem == stem)
	}

	pub(super) fn offering(&self, stem: &str) -> bool {
		self.active.get(stem).is_some_and(|open| !open.retired)
	}

	pub(super) fn watch_for(&self, stem: &str) -> Option<Watch> {
		self.active.get(stem).filter(|active| !active.retired)?;
		self.watch.clone()
	}

	pub(super) fn retire_departed(&mut self, departed: impl Fn(&Origin, u64) -> bool) {
		self.waiting.retain(|view| !departed(&view.origin, view.admitted));
		for active in self.active.values_mut() {
			if departed(&active.origin, active.admitted) {
				active.retire();
			}
		}
	}

	pub(super) fn inspected(&mut self, routes: &PublicationRoutes) -> bool {
		// Replace the queue on each inspection. Never retain an offer for a
		// previous inbox or reserve a worker just because a peer opened a DM.
		self.offers = routes
			.direct_scopes()
			.into_iter()
			.map(|scope| {
				let conversation = ConversationId::new(scope.conversation());
				View {
					stem: crate::bot::store::data_stem(&conversation, Some(&scope)),
					origin: Origin {
						conversation,
						kind: Kind::Direct,
						direct_scope: Some(scope),
					},
					admitted: routes.probe(),
					turn: None,
				}
			})
			.collect();
		// Resume after the most recent admission, even if the same snapshot
		// arrives repeatedly while the host is full.
		if let Some(at) = self
			.offers
			.iter()
			.position(|view| Some(&view.stem) == self.last_offer.as_ref())
		{
			self.offers.rotate_left(at + 1);
		}
		self.unconfirmed.inspect(routes.probe(), routes.connection())
	}

	pub(super) fn host_has_ended(&self, handle: Handle) -> bool {
		self.unconfirmed.host_has_ended(handle)
	}

	pub(super) fn forget(&mut self, stem: &str) {
		self.offers.retain(|view| view.stem != stem);
		self.waiting.retain(|view| view.stem != stem);
		if let Some(active) = self.active.get_mut(stem) {
			active.retire();
		}
	}

	pub(super) fn reset(&mut self) {
		self.offers.clear();
		self.last_offer = None;
		self.next_rotation = None;
		self.watch = None;
		self.waiting.clear();
		// Each in-flight open still owns its place until its writes settle.
		for active in self.active.values_mut() {
			active.retire();
		}
	}
}

pub(in crate::bot::engine) fn host_has_ended(shown: &Shown, handle: Handle) -> bool {
	shown.shared.borrow().host_has_ended(handle)
}

/// The shown session sends one turn at a time so its history stays in order.
/// While a write settles, the same feed stays claimed even if its turn starts
/// or ends. A missed write leaves the agent line available to open the card.
#[derive(Default)]
pub(super) struct Pending {
	last: Option<Handle>,
	waiting: VecDeque<Turn>,
	publication: Weak<watch::Sender<()>>,
	/// Repeated seat changes require a single read of the current seat.
	reseat: bool,
	sending: bool,
}

impl Pending {
	pub(super) fn retire(&mut self) {
		self.waiting.clear();
		if let Some(done) = self.publication.upgrade() {
			done.send_replace(());
		}
	}
}

/// An existing session can show a new turn while it waits for the shared
/// provider. The turn keeps its original route when the provider is busy.
pub(in crate::bot::engine) fn queued<R: Rooms>(
	env: &Env<'_, R>,
	id: TurnId,
	origin: &Origin,
	stem: &str,
	feed: &Rc<Feed>,
) {
	// A view being opened by an earlier turn must list that turn first.
	if env.shown_threads.shared.borrow().busy(stem) {
		return;
	}
	let shown = env
		.shown_threads
		.held
		.borrow()
		.iter()
		.find(|one| one.route.stem == stem && one.route.origin == *origin)
		.map(|one| one.handle);
	if let Some(shown) = shown {
		let source = source(env, id);
		if matches!(source.1, AgentNumber::Settled(Some(_))) {
			let place = (id, &origin.conversation, origin.kind);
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
	publish(env, shown, place, feed, source(env, place.0), None).await;
}

/// Rebind existing views and pending publications to the shared worker.
pub(in crate::bot::engine) fn bind_shared_worker(shown: &Shown, watch: &Watch) {
	shown.shared.borrow_mut().watch = Some(watch.clone());
	shown.update_shared_watch(watch);
}

/// Bind the current worker and queue a view for a turn's conversation.
/// The publisher can open it later without holding up the worker.
pub(in crate::bot::engine) fn shared_view<R: Rooms>(
	env: &Env<'_, R>,
	watch: Watch,
	origin: &Origin,
	stem: &str,
	turn: Option<(TurnId, &Rc<Feed>)>,
) {
	let shown = &env.shown_threads;
	bind_shared_worker(shown, &watch);
	let mut shared = shown.shared.borrow_mut();
	let held = shown.held.borrow();
	if !admit_view(&held, &mut shared, stem) {
		return;
	}
	let turn = turn.and_then(|(id, feed)| {
		let handle = feed.handle();
		let listed = held
			.iter()
			.any(|one| one.route.stem == stem && one.turn_links.last == Some(handle))
			|| shared
				.active
				.get(stem)
				.and_then(|active| active.turn.as_ref())
				.is_some_and(|(listed, _)| *listed == handle)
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
			publication: feed.publishing(),
		})
	});
	shared.waiting.push_back(View {
		origin: origin.clone(),
		admitted: env.rooms.publication_probe(),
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
	if shared.busy(stem) || held.iter().any(|one| one.route.stem == stem && one.turn_links.sending) {
		return false;
	}
	let displaced = shared
		.waiting
		.iter()
		.enumerate()
		.rfind(|(at, view)| {
			(shared.active.contains_key(&view.stem)
				|| held
					.iter()
					.any(|one| one.route.stem == view.stem && one.turn_links.sending))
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
		publication: feed.publishing(),
	});
	shown.news.notify_one();
}

/// Rebind each affected watch through its current seat. One pending flag
/// follows each shown room, even while its earlier publication is in flight.
pub(super) fn reseated(shown: &Shown, changed: &[ConversationId]) {
	for one in shown.held.borrow_mut().iter_mut() {
		if one.route.origin.kind == Kind::Room
			&& one.publication.is_some()
			&& changed.contains(&one.route.origin.conversation)
		{
			one.turn_links.reseat = true;
		}
	}
}

pub(super) fn ready<R: Rooms>(env: &Env<'_, R>, active: usize, retiring: usize) -> Vec<Job> {
	let slots = MAX_OPEN.saturating_sub(active);
	let shown = &env.shown_threads;
	let retiring = retiring + shown.retiring.borrow().len();
	let mut held = shown.held.borrow_mut();
	let mut shared = shown.shared.borrow_mut();
	let mut ready: Vec<_> = held
		.iter_mut()
		.filter(|one| !one.turn_links.sending && !shared.active.contains_key(&one.route.stem))
		.filter_map(|one| {
			let job = if std::mem::take(&mut one.turn_links.reseat) {
				Job::Reseat(one.handle, one.route.origin.conversation.clone())
			} else {
				let turn = one.turn_links.waiting.pop_front()?;
				one.turn_links.publication = Rc::downgrade(&turn.publication);
				Job::List(one.handle, turn)
			};
			one.turn_links.sending = true;
			Some(job)
		})
		.take(slots)
		.collect();
	while ready.len() < slots {
		let Some((handle, disposition)) = shared.unconfirmed.ready() else {
			break;
		};
		ready.push(Job::RetryRetirement(handle, disposition));
	}
	while ready.len() < slots && !shared.waiting.is_empty() {
		let space = view_budget::space(env, &held, &shared, retiring);
		let Some(at) = shared.waiting.iter().position(|view| {
			view.turn.as_ref().is_none_or(|turn| matches!(turn.source.1, AgentNumber::Settled(_)))
				&& !shared.active.contains_key(&view.stem)
				&& !held.iter().any(|one| one.route.stem == view.stem && one.turn_links.sending)
				// A view from the same saved workspace may own a different DM callback.
				// Leave the new view pending until inspection retires the old one.
				&& held.iter().find(|one| one.route.stem == view.stem).map_or_else(
					|| space.can_open(),
					|one| one.route.origin == view.origin,
				)
		}) else {
			break;
		};
		let Some(view) = shared.waiting.remove(at) else { break };
		let archive = if let Some(at) = held.iter().position(|one| one.route.stem == view.stem) {
			let one = held.remove(at);
			held.push(one);
			None
		} else {
			space.evict(&mut held)
		};
		shared.active.insert(
			view.stem.clone(),
			Opening {
				origin: view.origin.clone(),
				admitted: view.admitted,
				turn: view
					.turn
					.as_ref()
					.map(|turn| (turn.feed.handle(), Rc::downgrade(&turn.publication))),
				retired: false,
			},
		);
		ready.push(Job::Open(view, archive));
	}
	// Keep half of the publication slots available for live turns, even
	// when a workspace reconnects with many private conversations.
	let mut full = false;
	while active + ready.len() < MAX_OPEN / 2 {
		let Some(view) = shared.offers.pop_front() else { break };
		if shared.busy(&view.stem) {
			continue;
		}
		if let Some(one) = held.iter_mut().find(|one| one.route.stem == view.stem) {
			if one.route.origin == view.origin && one.advertised_link.is_none() && !one.turn_links.sending {
				one.turn_links.sending = true;
				ready.push(Job::RetryDirect(one.handle));
			}
			continue;
		}
		// Even at capacity, keep retrying existing publications above.
		if full {
			continue;
		}
		let space = view_budget::space(env, &held, &shared, retiring);
		if !matches!(space, view_budget::Space::Free) {
			if retiring > 0 {
				shared.offers.push_front(view);
				break;
			}
			// Prefer an idle invitation. If all views have history, archive
			// one idle view just as a new turn would. Never stop its worker.
			// Wait for cleanup and limit rotation even during a burst of probes.
			let now = tokio::time::Instant::now();
			if let view_budget::Space::Replace(at) = space
				&& shared.next_rotation.is_none_or(|after| now >= after)
			{
				shared.next_rotation = Some(now + std::time::Duration::from_secs(15));
				let old = held.remove(at);
				let disposition = if old.watch.is_offer() {
					Disposition::CloseAndWithdraw
				} else {
					Disposition::Archive(super::Status::Closed)
				};
				shown.retire(old, disposition);
				shared.offers.push_front(view);
				break;
			}
			full = true;
			continue;
		}
		shared.last_offer = Some(view.stem.clone());
		shared.active.insert(
			view.stem.clone(),
			Opening {
				origin: view.origin.clone(),
				admitted: view.admitted,
				turn: None,
				retired: false,
			},
		);
		ready.push(Job::Offer(view));
	}
	ready
}

pub(super) fn retirement_ready(one: &super::One, shared: &Shared) -> bool {
	!one.turn_links.sending && shared.active.get(&one.route.stem).is_none_or(|job| !job.retired)
}

pub(super) async fn show<R: Rooms>(env: &Env<'_, R>, job: Job) {
	let shown = match job {
		Job::Offer(view) => {
			super::show(env, Some(Watch::offer()), view.origin, &view.stem, view.admitted).await;
			env.shown_threads.shared.borrow_mut().active.remove(&view.stem);
			return;
		}
		Job::Open(view, archive) => {
			if let Some(old) = archive
				&& !retire(env, old.handle, Disposition::Archive(super::Status::Closed), Some(&old)).await
			{
				// Cleanup took over the capacity reservation for the exact object.
				// The new turn remains reachable through its agent line.
				env.shown_threads.shared.borrow_mut().active.remove(&view.stem);
				return;
			}
			let View {
				origin,
				admitted,
				stem,
				turn,
			} = view;
			let shown = super::show(env, None, origin, &stem, admitted).await;
			if let Some(shown) = shown
				&& let Some(turn) = turn
				&& {
					let shared = env.shown_threads.shared.borrow();
					shared.watch_for(&stem).is_some() && !shared.host_has_ended(shown)
				} {
				list(env, shown, turn).await;
			}
			env.shown_threads.shared.borrow_mut().active.remove(&stem);
			return;
		}
		Job::RetryDirect(shown) => {
			super::publish_direct(env, shown).await;
			shown
		}
		Job::List(shown, turn) => {
			list(env, shown, turn).await;
			shown
		}
		Job::Reseat(shown, conversation) => {
			super::publish(env, shown, &conversation).await;
			shown
		}
		Job::RetryRetirement(handle, disposition) => {
			let recovered = disposition.apply(env, handle).await.is_ok();
			env.shown_threads
				.shared
				.borrow_mut()
				.unconfirmed
				.settled(handle, (!recovered).then(|| env.rooms.publication_probe()));
			if recovered {
				env.operator.withdrawal_confirmed(handle).await;
			}
			return;
		}
	};
	let mut held = env.shown_threads.held.borrow_mut();
	let mut retiring = env.shown_threads.retiring.borrow_mut();
	if let Some(one) = held
		.iter_mut()
		.chain(retiring.iter_mut().map(|retired| &mut retired.view))
		.find(|one| one.handle == shown)
	{
		one.turn_links.sending = false;
	}
}

async fn publish<R: Rooms>(
	env: &Env<'_, R>,
	shown: Handle,
	place: Place<'_>,
	feed: &Feed,
	(asked, number): Source,
	linked: Option<&watch::Sender<()>>,
) {
	let line = match number {
		AgentNumber::Settled(Some(number)) => agent_line(env, place, number).await,
		_ => None,
	};
	let (_, conversation, kind) = place;
	let posted = line.is_some();
	link(env, feed, shown, (asked, line), linked).await;
	if posted && kind == Kind::Room {
		super::publish(env, shown, conversation).await;
	}
}

async fn link<R: Rooms>(
	env: &Env<'_, R>,
	feed: &Feed,
	shown: Handle,
	listing: (Asked, Option<LineRef>),
	linked: Option<&watch::Sender<()>>,
) {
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
	if let Some(linked) = linked {
		linked.send_replace(());
	}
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
		Some(&turn.publication),
	)
	.await;
}

#[cfg(test)]
mod tests;
