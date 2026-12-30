//! Live membership owns its callback and original requests through settlement.
//! Observation wakes progress. Abandoning readiness never cancels the worker.
use crate::Error;
type Result<T> = core::result::Result<T, Error>;
use super::{Inbox, Session, realization};
use glowcap::{Argument, loam};
use rooms_application::content::session::{custody, results, workspace};
use rooms_glowcap::client::{
	Deadline, Tasks,
	workspace::{EffectStatus, Workspace},
};
use std::{cell::Cell, future::Future, num::NonZeroU64, rc::Rc};
use tokio::sync::watch;

mod connection;
mod direct_thread;
mod observation;
mod ownership;
mod preferences;
mod profile;
mod rate_retry;
pub(super) mod retirement;
mod startup;
pub(super) use ownership::Budget;
pub use ownership::DirectoryRegistrations;
pub(super) use ownership::Permit;
pub(super) use ownership::{Signals, spawn};

/// Keep this owner alongside the directory or conversation it realizes.
/// Readiness observers may be cancelled independently. A failed stage retains
/// its original request until retry or close. It cannot acquire newer intent.
pub struct Membership<P: Tasks> {
	_budget: Rc<Budget<P>>,
	stop: watch::Sender<bool>,
	retry: watch::Sender<u64>,
	ready: watch::Sender<Option<Result<()>>>,
	ended: watch::Sender<Option<Result<()>>>,
	active: Rc<Cell<bool>>,
	live: Rc<Cell<bool>>,
}
impl<P: Tasks> Membership<P> {
	pub(super) fn retry_retirement(&self) -> bool {
		if self.active.get() && matches!(*self.ended.borrow(), Some(Err(_))) {
			self.request_close();
			true
		} else {
			false
		}
	}
	pub(super) fn retry_signal(&self) -> watch::Sender<u64> {
		self.retry.clone()
	}
	pub fn is_active(&self) -> bool {
		self.active.get()
	}
	/// Whether this worker holds the membership it was started for. A failure
	/// afterwards, such as an unanswered read, is reported by [`Self::status`]
	/// and does not give the membership up.
	pub(super) fn is_live(&self) -> bool {
		self.active.get() && self.live.get()
	}
	pub fn status(&self) -> Option<Result<()>> {
		match self.ended.borrow().as_ref() {
			Some(Ok(())) => None,
			Some(Err(error)) => Some(Err(error.clone())),
			None => self.ready.borrow().clone(),
		}
	}
	pub(super) fn retirement_status(&self) -> Option<Result<()>> {
		self.ended.borrow().clone()
	}
	pub async fn ready(&self) -> Result<()> {
		// Retry may clear a startup failure while this worker is already
		// retiring. Its completion is an independent readiness barrier: no
		// sender will publish another ready value after cleanup finishes.
		tokio::select! {
			biased;
			ended = self.ended() => ended.and(Err(Error::closed("Membership worker has retired"))),
			ready = outcome(self.ready.subscribe()) => ready,
		}
	}
	/// Retry the retained stage, including an acquisition with a lost reply.
	/// A committed effect is observed, never sent as a fresh command. An
	/// admission whose outcome is unknown has given up its receipt, and the
	/// retry sends a fresh admission at once. A room's or a directory's worker
	/// also sends one itself once its delay passes.
	pub fn retry(&self) {
		if self.ended.borrow().is_some() || *self.stop.borrow() {
			return;
		}
		if !matches!(&*self.ready.borrow(), Some(Ok(()))) {
			self.ready.send_replace(None);
		}
		self.retry
			.send_modify(|generation| *generation = generation.wrapping_add(1));
	}
	pub async fn ended(&self) -> Result<()> {
		outcome(self.ended.subscribe()).await
	}
	pub async fn close(&mut self) -> Result<()> {
		self.request_close();
		self.ended().await
	}
	/// A worker whose cleanup failed tries it again. One that has ended keeps
	/// its result while its task gives up a pending receipt.
	pub(super) fn request_close(&self) {
		if self.active.get() && matches!(*self.ended.borrow(), Some(Err(_)) | None) {
			self.ended.send_replace(None);
		}
		self.stop.send_replace(true);
	}
}
impl<P: Tasks> Drop for Membership<P> {
	fn drop(&mut self) {
		self.stop.send_replace(true);
	}
}
async fn outcome(mut state: watch::Receiver<Option<Result<()>>>) -> Result<()> {
	loop {
		if let Some(result) = state.borrow_and_update().clone() {
			return result;
		}
		state
			.changed()
			.await
			.map_err(|_| Error::closed("Membership worker lost its close barrier"))?;
	}
}

enum Target {
	Direct,
	Directory {
		locator: String,
		name: custody::FieldKey<custody::DirectoryName>,
		_carrier: Option<super::retained::DirectoryGuard>,
	},
	Room {
		seat: custody::FieldKey<custody::RoomSeat>,
		subject: custody::FieldKey<custody::RoomSubject>,
		files: custody::FieldKey<custody::RoomFiles>,
		_carrier: Option<super::retained::DirectoryGuard>,
	},
}
#[derive(Clone, Copy)]
enum Lease {
	Directory(custody::FieldKey<custody::DirectoryName>),
	Room(custody::FieldKey<custody::RoomSeat>),
	Direct,
}
impl Target {
	fn lease(&self) -> Option<Lease> {
		match self {
			Self::Direct => None,
			Self::Directory { name, .. } => Some(Lease::Directory(*name)),
			Self::Room { seat, .. } => Some(Lease::Room(*seat)),
		}
	}
}
fn key<K>(entropy: &mut dyn crate::entropy::Entropy) -> Result<custody::FieldKey<K>> {
	let mut bytes = [0; 16];
	entropy
		.fill(&mut bytes)
		.map_err(|_| Error::platform_message("Membership entropy is unavailable"))?;
	let malformed = || Error::platform_message("Membership entropy is malformed");
	let slot = NonZeroU64::new(u64::from_be_bytes(bytes[..8].try_into().map_err(|_| malformed())?));
	let generation = NonZeroU64::new(u64::from_be_bytes(bytes[8..].try_into().map_err(|_| malformed())?));
	Ok(custody::FieldKey::new(
		slot.ok_or_else(|| Error::platform_message("Empty membership custody identity"))?,
		generation.ok_or_else(|| Error::platform_message("Empty membership custody generation"))?,
	))
}
impl<P: Tasks + Deadline + Clone + 'static> Session<P> {
	/// Observe or explicitly retry only the exact registration whose callback
	/// the local workspace currently holds.
	pub fn directory_registrations(&self) -> DirectoryRegistrations<P> {
		DirectoryRegistrations::new(&self.state.memberships)
	}
	pub async fn supervise_directory(
		&self,
		row: &workspace::Directory,
		locator: &str,
		entropy: &mut dyn crate::entropy::Entropy,
		mut receive: impl FnMut(
			&[Argument],
			Option<glowcap::Session>,
			&super::InboxOrigin,
		) -> core::result::Result<(), String>
		+ 'static,
	) -> Result<Membership<P>> {
		if locator.len() > 16384 {
			return Err(Error::invalid("Membership locator exceeds its bound"));
		}
		let permit = Permit::reserve(&self.state.memberships)?;
		let source = self.directory_source(row).await?;
		let mut selected = row.clone();
		selected.inbox = Some(key(entropy)?);
		let selection = workspace::InboxSelection::directory(&selected)
			.ok_or_else(|| Error::stale("Directory has no exact initiating source"))?;
		let target = Target::Directory {
			locator: locator.into(),
			name: key(entropy)?,
			_carrier: self.hold_directory_carrier(row.access).await?,
		};
		self.start_membership(
			source,
			selection,
			target,
			entropy,
			permit,
			move |_, args, delivering, origin| receive(args, delivering, origin).map(|()| Argument::Void),
		)
		.await
	}
	pub async fn supervise_room(
		&self,
		row: &workspace::Room,
		intent: &workspace::Intent,
		entropy: &mut dyn crate::entropy::Entropy,
		mut receive: impl FnMut(&[Argument], &super::InboxOrigin) -> core::result::Result<(), String> + 'static,
	) -> Result<Membership<P>> {
		let permit = Permit::reserve(&self.state.memberships)?;
		let source = self.room_source(row, intent).await?;
		let directory = workspace::RoomNickname::directory(intent, &row.directory)
			.ok_or_else(|| Error::stale("Room has no directory nickname"))?;
		let selection = workspace::InboxSelection::Room {
			id: row.id.clone(),
			directory: row.directory.clone(),
			nickname: workspace::RoomNickname::of(row, directory),
			access: row.access,
			accepted: row.accepted,
			public_entry: row.public_entry.clone(),
			publication: row.publication.clone(),
			source: row
				.source
				.ok_or_else(|| Error::stale("Room has no initiating source"))?,
			inbox: key(entropy)?,
		};
		let target = Target::Room {
			seat: key(entropy)?,
			subject: key(entropy)?,
			files: key(entropy)?,
			_carrier: self.hold_directory_carrier(directory.access).await?,
		};
		self.start_membership(source, selection, target, entropy, permit, move |_, args, _, origin| {
			receive(args, origin).map(|()| Argument::Void)
		})
		.await
	}
	pub async fn supervise_direct(
		&self,
		row: &workspace::Direct,
		entropy: &mut dyn crate::entropy::Entropy,
		receive: impl FnMut(
			&str,
			&[Argument],
			Option<glowcap::Session>,
			&super::InboxOrigin,
		) -> core::result::Result<Argument, String>
		+ 'static,
	) -> Result<Membership<P>> {
		let permit = Permit::reserve(&self.state.memberships)?;
		let source = self.direct_source(row).await?;
		let selected = workspace::InboxSelection::Direct {
			id: row.id.clone(),
			directory: row.directory.clone(),
			peer: row.peer.clone(),
			access: row.access,
			introduction: row.introduction.clone(),
			source: row
				.source
				.ok_or_else(|| Error::stale("Direct has no initiating source"))?,
			inbox: key(entropy)?,
		};
		self.start_membership(source, selected, Target::Direct, entropy, permit, receive)
			.await
	}
	async fn start_membership(
		&self,
		source: realization::Source<P>,
		selected: workspace::InboxSelection,
		target: Target,
		entropy: &mut dyn crate::entropy::Entropy,
		permit: Permit<P>,
		mut receive: impl FnMut(
			&str,
			&[Argument],
			Option<glowcap::Session>,
			&super::InboxOrigin,
		) -> core::result::Result<Argument, String>
		+ 'static,
	) -> Result<Membership<P>> {
		let changes = self.state.changes.subscribe(&self.state)?;
		let operation = crate::entropy::random_id(entropy, "membership-").map_err(|e| loam::refusal(e.to_string()))?;
		let operation = operation
			.text()
			.as_str()
			.ok_or_else(|| Error::platform_message("generated membership identifier is not text"))?
			.to_owned();
		let mut owner = retirement::Owner::new(self.state.writer.host.clone());
		if let workspace::InboxSelection::Directory {
			inbox,
			allocation: rooms_application::directory::registration::NicknameAllocation::Exact,
			..
		} = &selected
		{
			owner.exact_registration = Some(*inbox);
		}
		if let (workspace::InboxSelection::Room { inbox, .. }, Target::Room { seat, .. }) = (&selected, &target) {
			owner.room = Some((*inbox, *seat));
		}
		let profile = match &target {
			Target::Room { seat, .. } => Some(profile::Seat::new(*seat)),
			_ => None,
		};
		let profile_updates = profile.as_ref().map(|profile| profile.updates.subscribe());
		let advertised = profile.as_ref().map(|profile| profile.updates.clone());
		let (delivered, heard) = watch::channel(0u64);
		let mut inbox = self
			.open_inbox(selected.clone(), move |verb, args, delivering, origin| {
				delivered.send_modify(|count| *count = count.wrapping_add(1));
				let result = receive(verb, args, delivering, origin)?;
				if let Some(updates) = &advertised {
					profile::notice(updates, verb, args);
				}
				Ok(result)
			})
			.await?;
		owner.profile = profile.map(|profile| (profile, inbox.origin().clone()));
		if let workspace::InboxSelection::Direct { inbox, .. } = &selected {
			owner.direct_inbox = Some(*inbox);
		}
		let owner = Rc::new(owner);
		if matches!(selected, workspace::InboxSelection::Direct { .. }) {
			let mut publication_entropy = [0; glowcap::Host::DURABLE_ENTROPY_BYTES];
			if let Err(error) = entropy
				.fill(&mut publication_entropy)
				.map_err(|e| loam::refusal(e.to_string()))
				.and_then(|()| inbox.publish(&self.state.writer.host, publication_entropy))
			{
				return Err(crate::cleanup::failed(
					Error::from(error),
					inbox.close().await.map_err(Error::from),
				));
			}
		}
		let prepared = match self.state.writer.root() {
			Ok(owner) => source.prepare_inbox(&owner, &selected, inbox.reference()).await,
			Err(error) => Err(Error::from(error)),
		};
		let installation = match prepared {
			Ok(installation) => installation,
			Err(error) => return Err(crate::cleanup::failed(error, inbox.close().await.map_err(Error::from))),
		};
		if self.state.closing.get() {
			return Err(crate::cleanup::failed(
				Error::closed("Session is closing"),
				inbox.close().await.map_err(Error::from),
			));
		}
		let budget = self.state.memberships.clone();
		if budget.contains(&operation) {
			return Err(crate::cleanup::failed(
				Error::busy("Membership identity is already active"),
				inbox.close().await.map_err(Error::from),
			));
		}
		let workspace = installation.1.workspace().clone();
		let retirement = Some(owner);
		let retained_retirement = retirement.clone();
		let startup_budget = budget.clone();
		let platform = self.state.platform.clone();
		let recovery = self.state.discovery_refresh.clone();
		let writer = self.state.writer.clone();
		let awaited = self.state.awaited.clone();
		let worker_budget = Rc::downgrade(&budget);
		Ok(ownership::spawn(
			&self.state.platform,
			&budget,
			operation.clone(),
			retained_retirement,
			move |signals| async move {
				let finished = signals.finished;
				let mut worker = Worker {
					lease: match &selected {
						workspace::InboxSelection::Direct { .. } => Some(Lease::Direct),
						_ => target.lease(),
					},
					writer,
					awaited,
					budget: worker_budget,
					inbox,
					selected,
					ready: signals.ready,
					finished: finished.clone(),
					stopping: signals.stopping,
					retrying: signals.retrying,
					workspace,
					changes,
					installed: false,
					live: signals.live,
					expiry: None,
					platform,
					retirement,
					recovery,
					submission: None,
					preferences: preferences::Preferences::default(),
					profile_updates,
					heard,
					rate_retry: rate_retry::Window::new(&operation),
					resends: rate_retry::Paced::new(&operation),
				};
				let mut cancellation = worker.stopping.clone();
				let retirement = worker.retirement.clone();
				let member = worker.retirement.clone();
				let outcome = tokio::select! {
					biased;
					_ = cancellation.changed() => Ok(()),
					() = async {
						match &member {
							Some(owner) => owner.room_ended.notified().await,
							None => std::future::pending().await,
						}
					} => {
						// Being put out is no failure to recover from, so neither a
						// new connection, another name nor a restart goes back in.
						// The row says so before the upstream cleanup, so a press to
						// go back in never meets a row that still asks.
						worker.expiry = Some(Expiry::PutOut);
						worker.expire().await
					},
					ended = async {
						match retirement {
							Some(owner) => owner.ended().await.map_err(Error::from),
							None => std::future::pending().await,
						}
					} => {
						worker.recovery.recover();
						ended
					},
					outcome = worker.run(installation, source, &target, &operation, permit, startup_budget) => outcome,
				};
				worker.live.set(false);
				// Keep the directory carrier through retirement of any
				// admission still owned by the worker after this select.
				if worker.ready.borrow().is_none() {
					worker.ready.send_replace(Some(match &outcome {
						Ok(()) => Err(Error::closed("Membership closed before readiness")),
						Err(error) => Err(error.clone()),
					}));
				}
				loop {
					// The outer cancellation wait owns a different receiver. Consume
					// the signal that starts this cleanup so it cannot also retry a
					// failed barrier under the same expired deadline.
					worker.stopping.borrow_and_update();
					worker.retrying.borrow_and_update();
					let closed = worker.cleanup().await;
					if closed.is_ok()
						|| (worker.inbox.drained()
							&& worker.retirement.is_none()
							&& worker.submission.is_none()
							&& worker.expiry.is_none())
					{
						// The close ends here for whoever asked for it. This task
						// then gives up the pending preference's receipt, which can
						// wait for its executor, so no close waits on that run.
						let ended = crate::cleanup::combine(outcome, closed);
						finished.send_replace(Some(ended.clone()));
						worker.release_abandoned().await;
						return ended;
					}
					// Requests arriving during this attempt receive its result.
					// Consume them before publishing failure so an abandoned view
					// cannot accidentally start another refused cleanup attempt.
					worker.stopping.borrow_and_update();
					worker.retrying.borrow_and_update();
					finished.send_replace(Some(crate::cleanup::combine(outcome.clone(), closed)));
					// Exact failed cleanup remains owned until a later close or retry.
					tokio::select! {
						_ = worker.stopping.changed() => {},
						_ = worker.retrying.changed() => {},
					}
				}
			},
		))
	}
}
/// Why the row has to give up what this worker leased.
#[derive(Clone, Copy)]
enum Expiry {
	/// Its connection was lost, and the row still asks to be in.
	ConnectionLost,
	/// The room put it out, so the row stops asking.
	PutOut,
}
/// A callback and its exact initiating source outlive readiness waits. Shared
/// change feeds wake this owner, which rechecks its own held authority.
/// Only the four permitted startup workers retain bounded encoded candidates.
/// Live workers keep scalar selections, never full workspace snapshots.
struct Worker<P: Tasks> {
	writer: Rc<super::executor::Writer>,
	/// The session's waits on receipts, where this worker waits on each
	/// receipt it reads back.
	awaited: Rc<super::awaited::Awaited>,
	budget: std::rc::Weak<Budget<P>>,
	lease: Option<Lease>,
	inbox: Inbox<P>,
	selected: workspace::InboxSelection,
	ready: watch::Sender<Option<Result<()>>>,
	finished: watch::Sender<Option<Result<()>>>,
	stopping: watch::Receiver<bool>,
	retrying: watch::Receiver<u64>,
	workspace: Workspace<P>,
	changes: super::changes::Wake,
	installed: bool,
	live: Rc<Cell<bool>>,
	// Why the row must give up this lease. Kept until that write lands, since
	// cleanup can retire the observer before a refused write is retried.
	expiry: Option<Expiry>,
	platform: P,
	retirement: Option<Rc<retirement::Owner>>,
	recovery: Rc<super::watching::Refresh>,
	submission: Option<rooms_glowcap::client::workspace::Submission>,
	preferences: preferences::Preferences<P>,
	profile_updates: Option<watch::Receiver<bool>>,
	/// Counts every call the room delivers to this membership's inbox, the
	/// evidence that the room answers again.
	heard: watch::Receiver<u64>,
	/// Paces resends that a room's delivery starts.
	resends: rate_retry::Paced,
	rate_retry: rate_retry::Window,
}
impl<P: Tasks + Deadline + Clone + 'static> Worker<P> {
	async fn stage<T, F, Fut, E>(&mut self, mut attempt: F) -> Result<Option<T>>
	where
		F: FnMut() -> Fut,
		Fut: Future<Output = core::result::Result<T, E>>,
		E: Into<Error>,
	{
		loop {
			let result = tokio::select! {
				biased;
				_ = self.stopping.changed() => return Ok(None),
				result = async {
					let _inspection = self.changes.inspect().await;
					attempt().await
				} => result,
			};
			match result {
				Ok(value) => return Ok(Some(value)),
				Err(failure) => {
					if !self.failed(failure.into()).await? {
						return Ok(None);
					}
				}
			}
		}
	}
	/// Whether the stage may go on: the owner still holds the selection this
	/// worker serves. An uninstalled worker holds nothing to compare. A read
	/// that fails is no answer, so it is published and read again at the next
	/// retry, as `changed` does with its own read.
	async fn selection_holds(&mut self) -> Result<bool> {
		if !self.installed {
			return Ok(true);
		}
		loop {
			let read = {
				let _inspection = self.changes.inspect().await;
				self.workspace.owner_snapshot(&self.writer.root()?).await
			};
			match read {
				Ok(snapshot) => {
					return Ok(self.selected.matches(&snapshot.intent));
				}
				Err(failure) => {
					if !self.read_failed(failure.into()).await? {
						return Ok(false);
					}
				}
			}
		}
	}
	async fn retry_selection_current(&mut self) -> Result<bool> {
		if *self.stopping.borrow() {
			return Ok(false);
		}
		Ok(self.selection_holds().await? && !*self.stopping.borrow())
	}
	/// Wait at least `retry_ms` within the worker's finite automatic window,
	/// then go on if the selection still holds.
	async fn retry_after(&mut self, retry_ms: u64) -> Result<bool> {
		// A retry requested during an automatic cooldown cannot accumulate into
		// another window after exhaustion. Only a later explicit request resets it.
		self.retrying.borrow_and_update();
		let proceed = match self.rate_retry.delay(retry_ms, self.platform.monotonic_millis()) {
			Some(delay) => rate_retry::wait(&self.platform, &mut self.stopping, delay).await,
			None => {
				// Exhaustion retains the exact worker and diagnostic. Ordinary
				// workspace wakes cannot start another automatic retry window.
				if *self.stopping.borrow() {
					return Ok(false);
				}
				tokio::select! {
					biased;
					_ = self.stopping.changed() => false,
					changed = self.retrying.changed() => {
						if changed.is_err() { false } else { self.rate_retry.reset(); true }
					}
				}
			}
		};
		if proceed {
			self.retry_selection_current().await
		} else {
			Ok(false)
		}
	}
	async fn failed(&mut self, failure: crate::Error) -> Result<bool> {
		let retry = failure.admission_retry();
		self.ready.send_replace(Some(Err(failure)));
		if let Some(retry) = retry {
			return self.retry_after(retry.retry_ms).await;
		}
		let changed = self.changed().await?;
		if changed {
			self.rate_retry.reset();
			if !self.selection_holds().await? {
				return Ok(false);
			}
			self.ready.send_replace(self.live.get().then_some(Ok(())));
		}
		Ok(changed)
	}
}
