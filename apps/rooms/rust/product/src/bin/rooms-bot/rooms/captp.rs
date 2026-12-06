//! The CapTP implementation of [`Rooms`]: an attached view over a session
//! capability the operator was granted. The bot is its own Host with its own
//! identity, so the session can be on another machine and the access can be
//! paused or revoked without touching the session's owner.
//!
//! The mapping is one view call to one method, named in `map`. The only
//! state kept here is the connection. A call that finds the connection gone
//! drops it, and the next call dials again, so reattaching is driven by the
//! engine's own backoff.
mod command;
mod dial;
mod direct_events;
mod hosting;
mod map;
mod names;
mod publications;

use super::{
	ActionSettled, Attachment, Base, Batch, Called, ConversationId, Cursor, Echo, FETCH_DEADLINE, Handback, Handle,
	Holder, Hosted, LineLink, OpenSettled, Outcome, Outgoing, RoomWatch, Rooms, RoomsError, RoomsErrorKind, Share,
	Shared, Wait,
};
use crate::bot::{
	error::Error,
	identity,
	link::Link,
	store::{Log, Store},
};
use command::Command;
pub use dial::{Dial, Failure, Live};
use hosting::{HOSTING_ENDED, link};
use map::Ask;
use names::Names;
use rooms_application::{content::session::workspace::Conversation, room::profile::MemberKind};
use rooms_glowcap::client::workspace::{EffectStatus, Hosting};
use rooms_platform::HostPlatform;
use rooms_services::session::attached;
use std::{
	cell::{Cell, RefCell},
	path::Path,
	rc::Rc,
};
use tokio::{
	sync::{Mutex, Notify, mpsc},
	time::sleep,
};

/// The session command by which any access that speaks as the member says
/// the member is a bot in a room where it names no kind.
const DECLARE_BOT: &str = "declareBot";
/// The most reads one echo check makes: enough to pass every event a
/// session retains, a page of [`attached::MAX_BATCH`] at a time.
const MAX_ECHO_READS: usize = attached::MAX_ACTIVITY_EVENTS / attached::MAX_BATCH + 1;

pub struct Attached {
	root: std::path::PathBuf,
	dial: Dial,
	log: Log,
	connection: RefCell<Option<Rc<Live>>>,
	/// Held while dialing, so two calls that find no connection dial once.
	dialing: Mutex<()>,
	/// Where every connection's inbox puts the calls readers make, and where
	/// [`Rooms::called`] takes them. The session holds at most this many
	/// unanswered for one hosting.
	calls: mpsc::Sender<Called>,
	called: Mutex<mpsc::Receiver<Called>>,
	room_needs_kind: Notify,
	publications: publications::Seats,
}

fn undeclared_room_name(conversations: &[Conversation]) -> Option<&str> {
	conversations.iter().find_map(|row| match row {
		Conversation::Room(room) if room.profile.kind == MemberKind::Undeclared => room.id.text().as_str(),
		_ => None,
	})
}

impl Attached {
	/// Prepare to attach with the bot's own identity. Nothing is dialed yet.
	pub fn open(store: &Store, link: Link) -> Result<Self, Error> {
		let seed = identity::seed(store)?;
		let (calls, called) = mpsc::channel(rooms_application::live::hosting::MAX_CALLS);
		Ok(Self {
			root: store.root().to_owned(),
			dial: Dial::new(link, Some(seed))?,
			log: store.logger(),
			connection: RefCell::new(None),
			dialing: Mutex::new(()),
			calls,
			called: Mutex::new(called),
			room_needs_kind: Notify::new(),
			publications: publications::Seats::default(),
		})
	}

	/// Close the connection, if there is one.
	pub async fn close(&self) {
		let held = self.connection.borrow_mut().take();
		if let Some(live) = held
			&& let Err(error) = live.close().await
		{
			self.log.line(&format!("closing the session connection: {error}"));
		}
	}

	pub(in crate::bot) async fn live(&self) -> Result<Rc<Live>, RoomsError> {
		if let Some(live) = self.connection.borrow().clone() {
			return Ok(live);
		}
		let _dialing = self.dialing.lock().await;
		if let Some(live) = self.connection.borrow().clone() {
			return Ok(live);
		}
		let live = Rc::new(self.dial.attach().await.map_err(map::dial_failure)?);
		self.log.line("attached to the session");
		*self.connection.borrow_mut() = Some(live.clone());
		Ok(live)
	}

	/// Name a failed call, and drop the connection when the failure says it is
	/// gone so the next call dials again.
	async fn failed(&self, live: &Rc<Live>, cause: attached::Error, ask: Ask) -> RoomsError {
		self.lost(live, &cause).await;
		map::failure(cause, ask)
	}

	/// The answer of a call made on `live`, mapped by `ok`, or its failure named
	/// for `ask`.
	async fn answered<T, U>(
		&self,
		live: &Rc<Live>,
		ask: Ask,
		result: Result<T, attached::Error>,
		ok: impl FnOnce(T) -> U,
	) -> Result<U, RoomsError> {
		match result {
			Ok(answer) => Ok(ok(answer)),
			Err(cause) => Err(self.failed(live, cause, ask).await),
		}
	}

	/// Drop the connection when `cause` says it is gone.
	pub(in crate::bot) async fn lost(&self, live: &Rc<Live>, cause: &attached::Error) {
		if map::connection_lost(cause) {
			self.forget(live, cause).await;
		}
	}

	/// Drop `live` as the connection, naming `cause`, when it still is.
	async fn forget(&self, live: &Rc<Live>, cause: &dyn std::fmt::Display) {
		let current = {
			let mut held = self.connection.borrow_mut();
			if held.as_ref().is_some_and(|held| Rc::ptr_eq(held, live)) {
				held.take()
			} else {
				None
			}
		};
		if let Some(lost) = current {
			self.log.line(&format!("lost the session: {cause}"));
			if let Err(error) = lost.close().await {
				self.log.line(&format!("closing the lost connection: {error}"));
			}
		}
	}
}

impl Rooms for Attached {
	async fn opening(&self, scope: &crate::bot::rooms::Scope, events: &[Cursor]) -> Result<super::Opening, RoomsError> {
		let live = self.live().await?;
		self.answered(
			&live,
			Ask::Read,
			direct_events::opening(&live, scope, events).await,
			|opening| opening,
		)
		.await
	}
	async fn scoped_base(&self, scope: &crate::bot::rooms::Scope) -> Result<Option<Base>, RoomsError> {
		let live = self.live().await?;
		let snapshot = match live.view.posting_snapshot().await {
			Ok(snapshot) => snapshot,
			Err(cause) => return Err(self.failed(&live, cause, Ask::Read).await),
		};
		Ok(scope.matches(&live.grant, &snapshot).then_some(Base(snapshot.revision)))
	}
	async fn publish_direct_thread(
		&self,
		handle: Handle,
		scope: &super::Scope,
		link: &LineLink,
		present: bool,
	) -> Result<(), RoomsError> {
		use rooms_application::content::session::custody::{Coordinate, Role};
		let live = self.live().await?;
		if live.number != handle.connection {
			return Err(RoomsError::new(RoomsErrorKind::Refused, HOSTING_ENDED));
		}
		let snapshot = match live.view.posting_snapshot().await {
			Ok(snapshot) => snapshot,
			Err(error) => return Err(self.failed(&live, error, Ask::Read).await),
		};
		let route = snapshot
			.intent
			.conversations
			.as_slice()
			.iter()
			.find_map(|row| match row {
				Conversation::Direct(row) if row.id.text().as_str() == Some(scope.conversation()) => {
					row.installed_access()
				}
				_ => None,
			});
		let route = route
			.filter(|_| scope.matches(&live.grant, &snapshot))
			.ok_or_else(|| RoomsError::new(RoomsErrorKind::Refused, "the original direct route is unavailable"))?;
		self.answered(
			&live,
			Ask::Send,
			live.view
				.publish_direct_thread(Coordinate::new(Role::DirectAccess, route), link.link(), present)
				.await,
			|()| (),
		)
		.await
	}
	async fn events(&self, after: &Cursor, wait: Wait) -> Result<Batch, RoomsError> {
		let live = self.live().await?;
		let mut raw = match live.view.events(after.as_str(), wait == Wait::Hold).await {
			Ok(raw) => raw,
			// A cursor does not outlive its session's run. Follow what the
			// restarted session reports now. Whatever it held between the last
			// read and the restart is gone, so the read is reported as a gap.
			Err(attached::Error::Stale) => {
				self.log
					.line("the session restarted. Reading its new activity from the start of this run");
				match live.view.events("", false).await {
					Ok(mut raw) => {
						raw.gap = true;
						raw
					}
					Err(cause) => return Err(self.failed(&live, cause, Ask::Read).await),
				}
			}
			Err(cause) => return Err(self.failed(&live, cause, Ask::Read).await),
		};
		let in_rooms = raw
			.events
			.iter()
			.any(|event| event.conversation.kind == attached::Kind::Room);
		let own_direct = crate::bot::direct_context::present(&self.root)
			&& raw.events.iter().any(|event| {
				event.conversation.kind == attached::Kind::Direct
					&& matches!(&event.notice, attached::Notice::Line(line) if line.operation.is_some() && line.from.is_some())
			});
		let peers = direct_events::peers(&raw);
		let snapshot = if in_rooms || own_direct || !peers.is_empty() {
			match live.view.snapshot().await {
				Ok(snapshot) => Some(snapshot),
				Err(cause) => return Err(self.failed(&live, cause, Ask::Read).await),
			}
		} else {
			None
		};
		if in_rooms && let Some(snapshot) = &snapshot {
			self.publications.observe(snapshot);
		}
		if in_rooms
			&& snapshot
				.as_ref()
				.is_some_and(|snapshot| undeclared_room_name(snapshot.intent.conversations.as_slice()).is_some())
		{
			self.room_needs_kind.notify_one();
		}
		let mut scopes = std::collections::BTreeMap::new();
		if !peers.is_empty()
			&& let Some(before) = &snapshot
		{
			scopes = match direct_events::admitted(&live, before, &peers).await {
				Ok(scopes) => scopes,
				Err(cause) => return Err(self.failed(&live, cause, Ask::Read).await),
			};
		}
		raw.unavailable |= peers.len() != scopes.len();
		let names = snapshot.as_ref().map(Names::of).unwrap_or_default();
		map::batch(
			raw,
			&names,
			&scopes,
			snapshot
				.as_ref()
				.filter(|_| own_direct)
				.map(|snapshot| (live.grant.as_str(), snapshot)),
		)
	}

	async fn base(&self) -> Result<Base, RoomsError> {
		let live = self.live().await?;
		self.answered(&live, Ask::Read, live.view.revision().await, Base).await
	}

	async fn send(&self, line: &Outgoing<'_>, base: Base) -> Result<Outcome, RoomsError> {
		let live = self.live().await?;
		let sent = match Command::of(line) {
			Command::Say { conversation, said } => live.view.say_at(line.operation, base.0, conversation, said).await,
			Command::Rewrite(arguments) => {
				let (name, arguments) = Command::edit(&arguments);
				match live.view.command(line.operation, base.0, name, arguments).await {
					// The edit committed and its receipt could not be given back
					// yet, so `keep` gives it back later.
					Err(attached::Error::Forfeited { .. }) => Ok(EffectStatus::Committed),
					sent => sent,
				}
			}
		};
		self.answered(&live, Ask::Send, sent, map::outcome).await
	}

	async fn observe(&self, line: &Outgoing<'_>, base: Base) -> Result<Outcome, RoomsError> {
		let live = self.live().await?;
		let looked = match Command::of(line) {
			Command::Say { conversation, said } => {
				live.view.observe_line(line.operation, base.0, conversation, said).await
			}
			Command::Rewrite(arguments) => {
				let (name, arguments) = Command::edit(&arguments);
				live.view.observe(line.operation, base.0, name, arguments).await
			}
		};
		match looked {
			Ok(status) => Ok(map::outcome(status)),
			Err(cause) if map::connection_lost(&cause) => Err(self.failed(&live, cause, Ask::Send).await),
			Err(cause) => map::observed(cause),
		}
	}

	async fn keep(&self, line: &Outgoing<'_>, base: Base) -> Result<Option<u64>, RoomsError> {
		let live = self.live().await?;
		let kept = match Command::of(line) {
			Command::Say { conversation, said } => {
				live.view.keep_line(line.operation, base.0, conversation, said).await
			}
			Command::Rewrite(arguments) => {
				let (name, arguments) = Command::edit(&arguments);
				live.view
					.keep_command(line.operation, base.0, name, arguments)
					.await
					.map(|()| None)
			}
		};
		match kept {
			Ok(number) => Ok(number),
			// Each try met a workspace that moved under it and adopted nothing,
			// so keeping is tried again after a wait.
			Err(attached::Error::Peer(attached::ClientError::WorkspaceConflict)) => Err(RoomsError::new(
				RoomsErrorKind::Unreachable,
				"the workspace kept changing while the line was being kept",
			)),
			// The view owns which failures never clear (`refuses_keeping`): the
			// line's receipt is released for those and kept, to try again, for
			// the rest.
			Err(cause) => {
				let refused = cause.refuses_keeping();
				let mut error = self.failed(&live, cause, Ask::Send).await;
				if refused {
					error.kind = RoomsErrorKind::Refused;
				} else if error.kind == RoomsErrorKind::Refused {
					error.kind = RoomsErrorKind::Unreachable;
				}
				Err(error)
			}
		}
	}

	async fn release(&self, line: &Outgoing<'_>, base: Base) -> Result<Handback, RoomsError> {
		let live = self.live().await?;
		let released = match Command::of(line) {
			Command::Say { conversation, said } => {
				live.view.release_line(line.operation, base.0, conversation, said).await
			}
			Command::Rewrite(_) => live.view.release_effect(line.operation).await,
		};
		self.answered(&live, Ask::Send, released, map::handback).await
	}

	async fn holder(&self, operation: &str) -> Result<Holder, RoomsError> {
		let live = self.live().await?;
		self.answered(&live, Ask::Holder, live.view.holder(operation).await, |holder| holder)
			.await
	}

	async fn held(&self) -> Result<Vec<String>, RoomsError> {
		if crate::bot::fault::fails(crate::bot::fault::Fail::HeldList) {
			return Err(RoomsError::new(
				RoomsErrorKind::Unreachable,
				"a fault made the list fail",
			));
		}
		let live = self.live().await?;
		self.answered(&live, Ask::Read, live.view.held().await, |held| held)
			.await
	}

	async fn own_nick(&self, conversation: &ConversationId) -> Result<Option<String>, RoomsError> {
		let live = self.live().await?;
		let snapshot = match live.view.snapshot().await {
			Ok(snapshot) => snapshot,
			Err(cause) => return Err(self.failed(&live, cause, Ask::Read).await),
		};
		Ok(Names::of(&snapshot).own(conversation.as_str()).map(str::to_owned))
	}

	async fn undeclared_room(&self) -> Result<Option<(ConversationId, Base)>, RoomsError> {
		let live = self.live().await?;
		let snapshot = match live.view.snapshot().await {
			Ok(snapshot) => snapshot,
			Err(cause) => return Err(self.failed(&live, cause, Ask::Read).await),
		};
		let room = undeclared_room_name(snapshot.intent.conversations.as_slice());
		Ok(room.map(|room| (ConversationId::new(room), Base(snapshot.revision))))
	}

	async fn room_needs_kind(&self) {
		self.room_needs_kind.notified().await;
	}

	async fn declare_bot(&self, operation: &str, room: &ConversationId, base: Base) -> Result<(), RoomsError> {
		let live = self.live().await?;
		let said = match live
			.view
			.command(operation, base.0, DECLARE_BOT, &[room.as_str().to_owned()])
			.await
		{
			// The room says so now. A receipt the session would not take back
			// yet is one of this bot's own, which the opens' owner settles.
			Err(attached::Error::Forfeited { .. }) => Ok(EffectStatus::Committed),
			said => said,
		};
		self.answered(&live, Ask::Send, said, |_| ()).await
	}

	/// Read activity from `after` to its head, at most [`MAX_ECHO_READS`]
	/// reads, looking for the line's event. A restarted session leaves only
	/// the receipt to tell. A gap, an event that can no longer be shown, a
	/// row that did not decode, or a head past the bound makes the answer
	/// unknowable.
	async fn echoed(&self, line: &Outgoing<'_>, after: &Cursor) -> Result<Echo, RoomsError> {
		let live = self.live().await?;
		let mut cursor = after.as_str().to_owned();
		for _ in 0..MAX_ECHO_READS {
			let batch = match live.view.events(&cursor, false).await {
				Ok(batch) => batch,
				Err(attached::Error::Stale) => return Ok(Echo::Restarted),
				Err(cause) => return Err(self.failed(&live, cause, Ask::Read).await),
			};
			if batch.events.iter().any(|event| map::echoes(event, line)) {
				return Ok(Echo::Found);
			}
			// A row that did not decode may be the echo itself.
			if batch.gap || batch.unavailable || batch.unreadable > 0 {
				return Ok(Echo::Unknowable);
			}
			if batch.events.is_empty() {
				return Ok(Echo::NotFound);
			}
			cursor = batch.cursor;
		}
		Ok(Echo::Unknowable)
	}

	async fn fetch(
		&self,
		attachment: &Attachment,
		destination: &Path,
		stop: impl Future<Output = ()>,
	) -> Result<u64, RoomsError> {
		let mut stop = std::pin::pin!(stop);
		let live = tokio::select! {
			biased;
			() = &mut stop => return Err(map::failure(attached::Error::Cancelled, Ask::Read)),
			live = self.live() => live?,
		};
		// The file's own time limit ends the fetch the way the caller's stop
		// does, at its next read, and is told as the limit it is.
		let late = Cell::new(false);
		let ended = async {
			tokio::select! {
				biased;
				() = stop => {}
				() = sleep(FETCH_DEADLINE) => late.set(true),
			}
		};
		match live.view.fetch(attachment, destination, ended).await {
			Ok(saved) => Ok(saved),
			Err(attached::Error::Cancelled) if late.get() => Err(RoomsError::new(
				RoomsErrorKind::Unreachable,
				format!("the file did not arrive within {} seconds", FETCH_DEADLINE.as_secs()),
			)),
			Err(cause) => Err(self.failed(&live, cause, Ask::Read).await),
		}
	}

	async fn settle_open(
		&self,
		operation: &str,
		base: Base,
		introduction: &attached::Introduction,
	) -> Result<OpenSettled, RoomsError> {
		if crate::bot::fault::fails(crate::bot::fault::Fail::SettlePending) {
			return Ok(OpenSettled::Pending);
		}
		if crate::bot::fault::fails(crate::bot::fault::Fail::SettleUnknown) {
			return Ok(OpenSettled::Unknown);
		}
		let live = self.live().await?;
		match live.view.introduce(operation, Some(base.0), introduction).await {
			Ok(attached::Opened::Opened { conversation, .. }) => Ok(OpenSettled::Opened(conversation)),
			Ok(attached::Opened::Reused { conversation, .. }) => Ok(OpenSettled::Reused(conversation)),
			Ok(attached::Opened::Unapplied(_)) => Ok(OpenSettled::Unapplied),
			Ok(attached::Opened::Uncertain(sent)) => Ok(match sent.status {
				EffectStatus::Unknown => OpenSettled::Unknown,
				// The open's own receipt may still settle, so the look repeats.
				EffectStatus::Pending | EffectStatus::Committed | EffectStatus::Unsent | EffectStatus::Conflict => {
					OpenSettled::Pending
				}
			}),
			Err(attached::Error::Unopened {
				receipt: attached::GiveBack::Released,
				..
			}) => Ok(OpenSettled::Released),
			Err(cause) => {
				let ask = map::open_ask(&cause);
				Err(self.failed(&live, cause, ask).await)
			}
		}
	}

	async fn release_open(
		&self,
		operation: &str,
		base: Base,
		introduction: &attached::Introduction,
	) -> Result<Handback, RoomsError> {
		let live = self.live().await?;
		match live.view.release_open(operation, base.0, introduction).await {
			Ok(answer) => Ok(map::handback(answer)),
			Err(cause) => {
				let ask = map::open_ask(&cause);
				Err(self.failed(&live, cause, ask).await)
			}
		}
	}

	async fn settle_action(&self, operation: &str) -> Result<ActionSettled, RoomsError> {
		if crate::bot::fault::fails(crate::bot::fault::Fail::SettlePending) {
			return Ok(ActionSettled::Pending);
		}
		let live = self.live().await?;
		match map::listed(live.view.settle_effect(operation).await) {
			Ok(settled) => Ok(settled),
			// A look sends nothing, so its refusal is the session's verdict on
			// the receipt, never one a later try clears.
			Err(cause) => Err(self.failed(&live, cause, Ask::Send).await),
		}
	}

	async fn release_action(&self, operation: &str) -> Result<Handback, RoomsError> {
		let live = self.live().await?;
		let released = live.view.release_effect(operation).await;
		self.answered(&live, Ask::Send, released, map::handback).await
	}
	async fn host<K: super::Live>(&self, state: &K, share: &Share) -> Result<Hosted, RoomsError> {
		let handle = self
			.hosting(None, async |live, hosting| {
				let object = hosting.open(state, None).await?;
				Ok(Handle {
					connection: live.number,
					object,
				})
			})
			.await?;
		match self.share::<K>(handle, share, None).await {
			Ok(share) => Ok(Hosted {
				handle,
				link: share.link,
			}),
			Err(unlinked) => {
				if let Err(error) = self.withdraw(handle).await {
					// tolerant: the session ends the object with the connection.
					self.log.line(&format!(
						"withdrawing a {} that was not linked: {}",
						K::KIND,
						error.message
					));
				}
				Err(unlinked)
			}
		}
	}
	async fn open<K: super::Live>(
		&self,
		state: &K,
		under: Option<(Handle, rooms_application::live::Held)>,
	) -> Result<Handle, RoomsError> {
		self.hosting(under.map(|(parent, _)| parent), async |live, hosting| {
			let under = under.map(|(parent, number)| (parent.object, number));
			let object = hosting.open(state, under).await?;
			Ok(Handle {
				connection: live.number,
				object,
			})
		})
		.await
	}
	async fn link(
		&self,
		parent: Handle,
		number: rooms_application::live::Held,
		target: Handle,
	) -> Result<(), RoomsError> {
		if parent.connection != target.connection {
			return Err(RoomsError::new(RoomsErrorKind::Refused, HOSTING_ENDED));
		}
		let ask =
			async |_: &Live, hosting: &Hosting<HostPlatform>| hosting.link(parent.object, number, target.object).await;
		self.hosting(Some(parent), ask).await
	}
	async fn share<K: super::Live>(
		&self,
		handle: Handle,
		share: &Share,
		named: Option<&super::ShareName>,
	) -> Result<Shared, RoomsError> {
		self.hosting(Some(handle), async |live, hosting| {
			let (id, name) = hosting.share(handle.object, share.clone(), named).await?;
			Ok(link(K::KIND, &live.locator, &name).map(|link| Shared { id, link }))
		})
		.await?
	}
	async fn publication_seats_changed(&self) -> Vec<ConversationId> {
		self.publications.next().await
	}
	async fn publish_thread(
		&self,
		handle: Handle,
		conversation: &ConversationId,
		key: &rooms_application::room::threads::PublicationKey,
		watch: &mut RoomWatch,
	) -> Result<(), RoomsError> {
		publications::publish(self, handle, conversation, key, watch).await
	}
	async fn withdraw(&self, handle: Handle) -> Result<(), RoomsError> {
		let ask = async |_: &Live, hosting: &Hosting<HostPlatform>| hosting.withdraw(handle.object).await;
		self.hosting(Some(handle), ask).await
	}
	async fn change<K: super::Live>(&self, handle: Handle, change: &K::Change) -> Result<(), RoomsError> {
		let ask = async |_: &Live, hosting: &Hosting<HostPlatform>| hosting.change::<K>(handle.object, change).await;
		self.hosting(Some(handle), ask).await
	}
	async fn called(&self) -> Called {
		match self.called.lock().await.recv().await {
			Some(called) => called,
			// This holds a sender of its own, so the queue never closes.
			None => std::future::pending().await,
		}
	}
	async fn settle(&self, called: &Called, outcome: Result<(), &str>) -> Result<(), RoomsError> {
		let outcome = outcome.map(|()| &[][..]);
		let ask = async |_: &Live, hosting: &Hosting<HostPlatform>| hosting.settle(called.call.id, outcome).await;
		self.hosting(Some(called.handle), ask).await
	}
}
