//! The operator's reference (ADR-0078): one live object of kind `bot` that
//! lists each turn the bot has open by its transcript. It has one share, at
//! full detail with operate, so whoever holds its link reaches every control
//! of every open turn, and through a turn its thread. The bot writes
//! that link to `operator.link` in its directory for its operator, and
//! nothing prints it.
//!
//! The share is named by a secret the bot keeps in `operator.secret`, so the
//! session keeps one link for the bot across its restarts and reconnects.
//! Deleting the secret gives a new link the next time the bot shares the
//! object, and the old link then reaches nothing.
//!
//! The object lasts as the connection that hosts it does. A turn whose
//! transcript a newer connection hosts opens the object again there, under
//! the same link. An uncertain change withdraws the object's authority.
//! Shared-agent turns that were listed can regain the control through a
//! replacement object on the same connection. When no route can answer a
//! request, the turn declines it.
use super::{
	Env,
	deliver::within,
	feed::{Feed, HOSTING_DEADLINE},
	shown_threads::turn_link,
};
use crate::bot::{
	ledger::TurnId,
	record::OPERATE,
	rooms::{Handle, OpenLiveError, Rooms, Share, ShareName},
	runner::OperatorListing,
	store::Store,
};
use rooms_application::{
	agents::bot::{Bot, Change, Status},
	live::{Controls, Detail, Held, Linked, Live, transcript},
	word::Word,
};
use rooms_platform::{entropy, storage};
use std::collections::BTreeMap;
use tokio::sync::{Mutex, Notify};

/// The file that holds the secret naming the operator's share.
pub const SECRET: &str = "operator.secret";
/// The file the operator reads the reference's link from.
pub const LINK: &str = "operator.link";

/// The object as one connection hosts it.
struct Shown {
	handle: Handle,
	/// The object's state with every change sent to the host.
	bot: Bot,
	/// The number each listed turn's transcript goes by.
	turns: BTreeMap<TurnId, Held>,
	/// The number the next turn goes by, or none once every number is taken.
	next: Option<Held>,
}

/// The operator's reference, once a turn has opened it. One call at a time
/// changes it, so two turns opening together open one object.
#[derive(Default)]
pub struct Operator {
	connected: std::cell::Cell<Option<u64>>,
	root: Mutex<Root>,
	news: Notify,
}

#[derive(Default)]
struct Root {
	shown: Option<Shown>,
	/// A root that may still occupy a slot on this attachment.
	pending: Option<PendingRoot>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum PendingRoot {
	Unconfirmed(u64),
	Withdrawing(Handle),
}

impl Root {
	fn waits_for_withdrawal(&self, connection: u64) -> bool {
		matches!(self.pending, Some(PendingRoot::Withdrawing(handle)) if handle.connection == connection)
	}

	fn can_open(&self, connection: u64) -> bool {
		match self.pending {
			Some(PendingRoot::Unconfirmed(owner)) => owner < connection,
			Some(PendingRoot::Withdrawing(handle)) => handle.connection < connection,
			None => true,
		}
	}
}

impl Operator {
	pub(super) fn connected(&self, connection: Option<u64>) {
		if let Some(number) = connection
			&& self.connected.get().is_none_or(|seen| number > seen)
		{
			self.connected.set(connection);
			self.changed();
		}
	}
	pub(super) fn changed(&self) {
		self.news.notify_one();
	}

	pub(super) async fn withdrawal_confirmed(&self, handle: Handle) {
		let mut root = self.root.lock().await;
		if root.pending == Some(PendingRoot::Withdrawing(handle)) {
			root.pending = None;
			self.changed();
		}
	}
}

/// The shared agent can start while this publisher reconciles the operator's
/// view. The feed map owns waiting turns and the publisher holds at most one
/// in-flight listing. Finish that mutation before shutdown closes the object.
pub async fn run<R: Rooms>(env: &Env<'_, R>, ended: impl Future<Output = ()>) {
	if !env.config.shared_session() {
		return;
	}
	let mut ended = std::pin::pin!(ended);
	// A first start has already read to the head before this task begins.
	env.operator.connected(env.rooms.operator_connection());
	let mut opened = None;
	let mut retry = None;
	let mut attempted = None;
	let mut delay = 1u64;
	loop {
		tokio::select! {
			biased;
			() = &mut ended => return,
			() = tokio::time::sleep_until(retry.unwrap_or_else(tokio::time::Instant::now)), if retry.is_some() => retry=None,
			() = env.operator.news.notified() => {}
		}
		// A new attachment never waits out a previous connection's backoff.
		let current = env.operator.connected.get();
		if current != attempted {
			attempted = current;
			retry = None;
			delay = 1;
		}
		if let Some(connection) = current
			&& opened != Some(connection)
			&& retry.is_none()
		{
			let mut root = env.operator.root.lock().await;
			if root.shown.as_ref().is_none_or(|one| one.handle.connection < connection) && root.can_open(connection) {
				lose_listings(env, &mut root.shown, false);
				match open(env, connection, &mut root.pending).await {
					Ok(shown) => {
						root.shown = Some(shown);
						root.pending = None;
					}
					Err(_) => {
						if delay == 1 {
							env.store.log("operator link unavailable on attachment");
						}
						// An uncertain open still owns its slot. Wait for withdrawal
						// confirmation or a new connection before opening another.
						if !matches!(root.pending, Some(PendingRoot::Unconfirmed(_))) {
							retry = Some(tokio::time::Instant::now() + std::time::Duration::from_secs(delay));
							delay = (delay * 2).min(30);
						}
					}
				}
			}
			if root
				.shown
				.as_ref()
				.is_some_and(|one| one.handle.connection == connection)
			{
				opened = Some(connection);
				delay = 1;
			}
		}
		// A single notification covers any number of feed changes.
		// Check shutdown between mutations, without dropping one in flight.
		if reconcile(env).await {
			env.operator.changed();
		}
	}
}

async fn reconcile<R: Rooms>(env: &Env<'_, R>) -> bool {
	let stale = {
		let root = env.operator.root.lock().await;
		root.shown
			.as_ref()
			.and_then(|one| one.turns.keys().find(|&&id| env.feed(id).is_none()).copied())
	};
	if let Some(id) = stale {
		done(env, id).await;
		return true;
	}
	let waiting = {
		let root = env.operator.root.lock().await;
		let feeds = env.feeds.borrow();
		[OperatorListing::Restoring, OperatorListing::Pending]
			.into_iter()
			.find_map(|state| {
				feeds.iter().find_map(|(&id, slot)| {
					let super::feed::Slot::Feed(feed) = slot else {
						return None;
					};
					// A known root is still retiring. Keep waiting turns eligible
					// until its withdrawal settles or its host ends.
					let transcript = feed.handle();
					let waiting_on_host = root.waits_for_withdrawal(transcript.connection)
						&& !turn_link::host_has_ended(&env.shown_threads, transcript);
					(feed.listing() == state && !waiting_on_host).then(|| (id, feed.clone()))
				})
			})
	};
	let Some((id, feed)) = waiting else {
		return false;
	};
	if !list(env, id, &feed).await {
		feed.listing_failed();
	}
	true
}

/// List turn `id` and confirm the operator can reach its transcript at operate.
pub(super) async fn list<R: Rooms>(env: &Env<'_, R>, id: TurnId, feed: &Feed) -> bool {
	let transcript = feed.handle();
	let mut root = env.operator.root.lock().await;
	if turn_link::host_has_ended(&env.shown_threads, transcript) {
		return false;
	}
	if root
		.shown
		.as_ref()
		.is_some_and(|one| one.handle.connection > transcript.connection)
	{
		return false;
	}
	if root
		.shown
		.as_ref()
		.is_none_or(|one| one.handle.connection != transcript.connection)
	{
		// An object an older connection hosted ended with it.
		lose_listings(env, &mut root.shown, false);
		if !root.can_open(transcript.connection) {
			return false;
		}
		match open(env, transcript.connection, &mut root.pending).await {
			Ok(opened) => {
				root.shown = Some(opened);
				root.pending = None;
			}
			Err(cause) => {
				env.store.log(&format!(
					"turn {}: the operator's reference does not open: {cause}",
					id.0
				));
				return false;
			}
		}
	}
	let Some(one) = root
		.shown
		.as_mut()
		.filter(|one| one.handle.connection == transcript.connection)
	else {
		return false;
	};
	let (Some(number), Some(kind)) = (one.next, Word::new(transcript::KIND)) else {
		return false;
	};
	let change = Change::Turn(Linked {
		kind,
		reference: number,
	});
	if let Err(refusal) = one.bot.fit(&change) {
		env.store.log(&format!(
			"turn {}: the operator's reference cannot list it: {refusal}",
			id.0
		));
		return false;
	}
	one.next = number.0.checked_add(1).map(Held);
	let handle = one.handle;
	let listed = match within(HOSTING_DEADLINE, env.rooms.link(handle, number, transcript)).await {
		Ok(()) => within(HOSTING_DEADLINE, env.rooms.change::<Bot>(handle, &change)).await,
		Err(error) => Err(error),
	};
	if let Err(error) = listed {
		lose_listings(env, &mut root.shown, env.config.shared_session());
		env.store.log(&format!(
			"turn {}: the operator's reference stops at a call the session failed: {}",
			id.0, error.message
		));
		retire_failed_reference(env, &mut root, handle).await;
		return false;
	}
	// tolerant: `fit` took the change above, so applying it cannot fail.
	let _ = one.bot.apply(change);
	one.turns.insert(id, number);
	feed.listed();
	true
}

/// Take turn `id` off the list once its transcript closes.
pub async fn done<R: Rooms>(env: &Env<'_, R>, id: TurnId) {
	let mut root = env.operator.root.lock().await;
	let Some(one) = root.shown.as_mut() else {
		return;
	};
	let Some(number) = one.turns.remove(&id) else {
		return;
	};
	let change = Change::Done(number);
	let handle = one.handle;
	if let Err(error) = within(HOSTING_DEADLINE, env.rooms.change::<Bot>(handle, &change)).await {
		lose_listings(env, &mut root.shown, env.config.shared_session());
		env.store.log(&format!(
			"turn {}: the operator's reference stops at a call the session failed: {}",
			id.0, error.message
		));
		retire_failed_reference(env, &mut root, handle).await;
		return;
	}
	if let Err(refusal) = one.bot.apply(change) {
		// tolerant: the host took the same change, and this copy only
		// answers what the next change may be.
		env.store.log(&format!(
			"the operator's reference lists a turn it cannot drop: {refusal}"
		));
	}
}

/// Revoke the listing facts before awaiting cleanup. A restored turn keeps
/// its original transcript and question deadline.
fn lose_listings<R: Rooms>(env: &Env<'_, R>, shown: &mut Option<Shown>, can_restore: bool) {
	if let Some(one) = shown.take() {
		for id in one.turns.into_keys() {
			if let Some(feed) = env.feed(id) {
				feed.listing_lost(can_restore);
			}
		}
	}
}

/// Close the reference and withdraw it as the bot stops serving.
pub async fn close<R: Rooms>(env: &Env<'_, R>) {
	let Some(one) = env.operator.root.lock().await.shown.take() else {
		return;
	};
	let closed = Change::End(Status::Closed);
	if let Err(error) = within(HOSTING_DEADLINE, env.rooms.change::<Bot>(one.handle, &closed)).await {
		// tolerant: withdrawing the object next ends it for every reader.
		env.store
			.log(&format!("the operator's reference could not close: {}", error.message));
	}
	withdraw(env, one.handle).await;
}

/// Open the object, share it under the bot's secret, and write the link for
/// the operator. A failure after the open withdraws the object.
async fn open<R: Rooms>(env: &Env<'_, R>, connection: u64, pending: &mut Option<PendingRoot>) -> Result<Shown, String> {
	let secret = secret(env.store)?;
	let bot = match env.rooms.operator_nick().and_then(|nick| Bot::new(nick).ok()) {
		Some(bot) => bot,
		None => Bot::new(env.harness.name().to_owned()).map_err(|refusal| refusal.to_string())?,
	};
	let share = share().ok_or("the share's controls were refused")?;
	let handle = if env.config.shared_session() {
		match env.rooms.open_operator(&bot, connection, HOSTING_DEADLINE).await {
			Ok(handle) => handle,
			Err(OpenLiveError::Failed(error)) => return Err(error.message),
			Err(OpenLiveError::Unconfirmed { connection, error }) => {
				*pending = Some(PendingRoot::Unconfirmed(connection));
				return Err(error.message);
			}
		}
	} else {
		within(HOSTING_DEADLINE, env.rooms.open(&bot, None))
			.await
			.map_err(|error| error.message)?
	};
	let written = match within(HOSTING_DEADLINE, env.rooms.share::<Bot>(handle, &share, Some(&secret))).await {
		Ok(shared) => {
			let link = shared.link;
			env.private_links.borrow_mut().insert(link.link().to_owned());
			env.store
				.write_bytes(LINK, format!("{}\n", link.link()).as_bytes())
				.map_err(|error| error.to_string())
		}
		Err(error) => Err(error.message),
	};
	if let Err(cause) = written {
		if env.config.shared_session() {
			remember_withdrawal(env, pending, handle);
		} else {
			withdraw(env, handle).await;
		}
		return Err(cause);
	}
	Ok(Shown {
		handle,
		bot,
		turns: BTreeMap::new(),
		next: Some(Held(1)),
	})
}

/// The reference's one share: every step of each turn, and the word every
/// control is marked with.
fn share() -> Option<Share> {
	Some(Share {
		detail: Detail::Full,
		controls: Controls::new([Word::new(OPERATE)?])?,
	})
}

/// The secret that names the reference's share, made the first time.
fn secret(store: &Store) -> Result<ShareName, String> {
	let mut secret = ShareName::default();
	match storage::read(&store.root().join(SECRET), secret.len() + 1) {
		Ok(Some(bytes)) => {
			return bytes.try_into().map_err(|_| {
				format!("{SECRET} holds no secret this bot made. Delete it, and the bot makes a new one and a new link")
			});
		}
		Ok(None) => {}
		Err(error) => return Err(format!("reading {SECRET}: {error}")),
	}
	entropy::fill(&mut secret).map_err(|error| error.to_string())?;
	store.write_bytes(SECRET, &secret).map_err(|error| error.to_string())?;
	Ok(secret)
}

async fn retire_failed_reference<R: Rooms>(env: &Env<'_, R>, root: &mut Root, handle: Handle) {
	if !withdraw(env, handle).await && env.config.shared_session() {
		remember_withdrawal(env, &mut root.pending, handle);
	}
}

fn remember_withdrawal<R: Rooms>(env: &Env<'_, R>, pending: &mut Option<PendingRoot>, handle: Handle) {
	turn_link::withdraw_unlinked(&env.shown_threads, handle);
	*pending = Some(PendingRoot::Withdrawing(handle));
}

/// Whether the host confirmed that this operator reference is gone.
async fn withdraw<R: Rooms>(env: &Env<'_, R>, handle: Handle) -> bool {
	match within(HOSTING_DEADLINE, env.rooms.withdraw(handle)).await {
		Ok(()) => true,
		Err(error) if error.live_object_gone() => true,
		Err(error) => {
			env.store.log(&format!(
				"the operator's reference could not be withdrawn: {}",
				error.message
			));
			false
		}
	}
}

#[cfg(test)]
#[test]
fn a_root_reservation_releases_only_after_withdrawal_or_reattachment() {
	use rooms_application::live::hosting::ObjectId;

	let mut root = Root::default();
	assert!(root.can_open(4));
	root.pending = Some(PendingRoot::Unconfirmed(4));
	assert!(!root.can_open(3));
	assert!(!root.can_open(4));
	assert!(root.can_open(5));
	assert!(!root.waits_for_withdrawal(4));

	let handle = Handle {
		connection: 4,
		object: ObjectId(7),
	};
	root.pending = Some(PendingRoot::Withdrawing(handle));
	assert!(!root.can_open(4));
	assert!(root.waits_for_withdrawal(4));
	assert!(root.can_open(5));
	assert!(!root.waits_for_withdrawal(5));
}
