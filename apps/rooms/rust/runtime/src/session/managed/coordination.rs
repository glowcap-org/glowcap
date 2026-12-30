//! Workspace rows select membership workers. They never reconstruct authority.
//! The embedding calls reconcile on admitted workspace changes and closes this
//! aggregate before closing the session. No timer or second grant ledger exists.
use crate::Error;
type Result<T> = core::result::Result<T, Error>;
use super::{Membership, Session};
use glowcap::Argument;
use rooms_application::content::session::{custody, workspace};
use rooms_glowcap::client::{Deadline, Tasks};
use std::collections::BTreeMap;
mod seats;
#[cfg(test)]
pub(super) mod tests;

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum MembershipTarget {
	Discovery(String),
	Directory(String),
	Room(String),
	Direct(String),
}
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Kind {
	Discovery,
	Directory,
	Room,
	Direct,
}
impl MembershipTarget {
	fn key(&self) -> (Kind, &str) {
		match self {
			Self::Discovery(id) => (Kind::Discovery, id),
			Self::Directory(id) => (Kind::Directory, id),
			Self::Room(id) => (Kind::Room, id),
			Self::Direct(id) => (Kind::Direct, id),
		}
	}
}
pub enum MembershipEvent<'a> {
	DirectorySnapshot {
		snapshot: &'a rooms_application::directory::Snapshot,
		origin: &'a super::InboxOrigin,
	},
	DirectoryChanged {
		event: rooms_application::directory::Event,
		origin: &'a super::InboxOrigin,
	},
	Notification {
		arguments: &'a [Argument],
		/// The session the notice arrived on. A directory's notices carry it,
		/// so the registered notice can name the transport the directory is
		/// reached over. A room's carry none.
		delivering: Option<glowcap::Session>,
		/// The exact initiating workspace endpoint, already checked by the inbox.
		/// Consumers retain this occurrence when mediating returned files.
		origin: &'a super::InboxOrigin,
	},
	Direct {
		verb: &'a str,
		arguments: &'a [Argument],
		delivering: Option<glowcap::Session>,
		origin: &'a super::InboxOrigin,
	},
}
pub type MembershipReceiver = Box<dyn FnMut(MembershipEvent<'_>) -> core::result::Result<Argument, String>>;

/// Which domain consumers the embedding has installed. This selects workers,
/// never grants authority. Every selected row still uses its saved source.
#[derive(Clone, Copy)]
pub struct MembershipKinds {
	pub discovery: bool,
	pub directories: bool,
	pub rooms: bool,
	pub directs: bool,
}
impl MembershipKinds {
	pub const ALL: Self = Self {
		discovery: true,
		directories: true,
		rooms: true,
		directs: true,
	};
	pub const ROOMS: Self = Self {
		discovery: false,
		directories: true,
		rooms: true,
		directs: false,
	};
}

/// Presentation facts only. Failure retains the corresponding worker and its
/// original request. Another reconcile retries that worker, not its effect,
/// unless its failure stands.
#[derive(Default)]
pub struct MembershipReport {
	pub ready: usize,
	pub failures: Vec<(MembershipTarget, crate::Error)>,
}
/// A failure stands when its catalog code names a change to wait for (the
/// row, the session's transports, an explicit retry) or when only a different
/// request can succeed. A registry holds it and reports it standing. The
/// recovery timer reattempts every other failure, and one whose cause clears
/// with time.
pub(super) fn stands(failure: &crate::Error) -> bool {
	failure.standing_retry().is_some()
}
/// One nickname copy per directory, bounded by 32 UTF-16 units and the directory
/// capacity. It outlives the borrowed snapshot so user edits can retire a worker.
/// Assigned nicknames remain output and cannot invalidate this request identity.
#[derive(PartialEq, Eq)]
enum Origin {
	Direct {
		directory: workspace::Id,
		peer: workspace::Id,
		access: Option<custody::FieldKey<custody::DirectAccess>>,
		introduction: Option<workspace::Introduction>,
		source: custody::FieldKey<custody::SessionAccess>,
	},
	Directory {
		access: custody::FieldKey<custody::DirectoryAccess>,
		source: custody::FieldKey<custody::SessionAccess>,
		nick: rooms_application::fields::Text<32>,
		allocation: rooms_application::directory::registration::NicknameAllocation,
	},
	Room {
		directory: workspace::Id,
		nickname: workspace::RoomNickname,
		access: Option<custody::FieldKey<custody::RoomAccess>>,
		accepted: Option<custody::FieldKey<custody::AcceptedAccess>>,
		public_entry: Option<workspace::PublicEntry>,
		publication: Option<rooms_application::fields::Text<128, true>>,
		source: custody::FieldKey<custody::SessionAccess>,
	},
}
impl Origin {
	fn direct(row: &workspace::Direct) -> Option<Self> {
		if row.closed {
			return None;
		}
		Some(Self::Direct {
			directory: row.directory.clone(),
			peer: row.peer.clone(),
			access: row.access,
			introduction: row.introduction.clone(),
			source: row.source?,
		})
	}
	fn directory(row: &workspace::Directory) -> Option<Self> {
		if !row.registers() {
			return None;
		}
		Some(Self::Directory {
			access: row.access,
			source: row.source?,
			nick: row.nick.clone(),
			allocation: row.nick_allocation,
		})
	}
	fn room(row: &workspace::Room, directory: &workspace::Directory) -> Option<Self> {
		if !row.requests_membership() {
			return None;
		}
		Some(Self::Room {
			directory: row.directory.clone(),
			nickname: workspace::RoomNickname::from_directory(directory),
			access: row.access,
			accepted: row.accepted,
			public_entry: row.public_entry.clone(),
			publication: row.publication.clone(),
			source: row.source?,
		})
	}
}
/// One saved row's worker. A start refused for a reason that stands is kept as
/// the refusal, so no recovery wake dials the address again.
struct Entry<P: Tasks> {
	origin: Origin,
	worker: Worker<P>,
}
enum Worker<P: Tasks> {
	Refused(crate::Error),
	Running(Membership<P>),
}

/// One bounded registry of scalar row identity and membership handles. It
/// retains neither snapshots nor upstream capabilities. Startup is awaited in
/// order so rows sharing one initiating endpoint do not claim the same mutation
/// sequence. Live callbacks and receipt execution continue independently.
pub struct Memberships<P: Tasks> {
	entries: BTreeMap<MembershipTarget, Entry<P>>,
	kinds: MembershipKinds,
}
impl<P: Tasks> Default for Memberships<P> {
	fn default() -> Self {
		Self {
			entries: BTreeMap::new(),
			kinds: MembershipKinds::ALL,
		}
	}
}
impl<P: Tasks> Memberships<P> {
	pub fn with_kinds(kinds: MembershipKinds) -> Self {
		Self {
			kinds,
			..Self::default()
		}
	}
}
enum Desired<'a> {
	Direct(&'a workspace::Direct),
	Directory(&'a workspace::Directory),
	Room(&'a workspace::Room, &'a workspace::Directory),
}
impl Desired<'_> {
	fn origin(&self) -> Result<Origin> {
		match self {
			Self::Direct(row) => Origin::direct(row),
			Self::Directory(row) => Origin::directory(row),
			Self::Room(row, directory) => Origin::room(row, directory),
		}
		.ok_or_else(|| Error::invalid("membership row has no bounded origin"))
	}
	fn matches(&self, origin: &Origin) -> bool {
		match (self, origin) {
			(
				Self::Direct(row),
				Origin::Direct {
					directory,
					peer,
					access,
					introduction,
					source,
				},
			) => {
				row.directory == *directory
					&& row.peer == *peer
					&& (introduction.is_some() || row.access == *access)
					&& row.introduction == *introduction
					&& row.source == Some(*source)
			}
			(
				Self::Directory(row),
				Origin::Directory {
					access,
					source,
					nick,
					allocation,
				},
			) => {
				row.access == *access
					&& row.source == Some(*source)
					&& row.nick == *nick
					&& row.nick_allocation == *allocation
			}
			(
				Self::Room(row, current_directory),
				Origin::Room {
					directory,
					nickname,
					access,
					accepted,
					public_entry,
					publication,
					source,
				},
			) => {
				row.directory == *directory
					&& nickname.matches_directory(current_directory)
					&& row.stands_through(*access, *accepted, public_entry.as_ref())
					&& row.publication == *publication
					&& row.source == Some(*source)
			}
			_ => false,
		}
	}
}
impl<P: Tasks + Deadline + Clone + 'static> Memberships<P> {
	/// Only an explicit outer retry opens a new attempt window for retained
	/// failed workers and refused starts. Workspace wakes and recovery timers
	/// cannot renew it.
	pub(super) fn retry_failed(&mut self) {
		self.entries.retain(|_, entry| match &entry.worker {
			Worker::Refused(_) => false,
			Worker::Running(membership) => {
				if membership.retirement_status().is_none() && matches!(membership.status(), Some(Err(_))) {
					membership.retry();
				}
				true
			}
		});
	}
	/// The person's retry for the membership of row `id`. A valid intent gives
	/// each id to one row, directory or conversation, so at most one target
	/// here holds it. A refused start is dropped so the next reconciliation starts it again,
	/// and a failed worker retries in place. Every other membership keeps
	/// waiting for its own retry. Returns whether the membership is under way
	/// now. One the worker already asks again by itself counts, so the person
	/// who pressed meanwhile hears that it runs, and then how it ends. So does
	/// one with no worker, as when its directory could not be reached to start
	/// one: the next reconciliation starts it.
	pub(super) fn retry(&mut self, id: &str) -> bool {
		let target = [
			MembershipTarget::Directory(id.into()),
			MembershipTarget::Room(id.into()),
			MembershipTarget::Direct(id.into()),
		]
		.into_iter()
		.find(|target| self.entries.contains_key(target));
		target.is_none_or(|target| self.retry_target(&target))
	}
	fn retry_target(&mut self, target: &MembershipTarget) -> bool {
		let Some(entry) = self.entries.get(target) else {
			return false;
		};
		match &entry.worker {
			Worker::Refused(_) => {
				self.entries.remove(target);
				true
			}
			Worker::Running(membership) => {
				if membership.retirement_status().is_some() {
					return false;
				}
				let status = membership.status();
				if matches!(status, Some(Err(_))) {
					membership.retry();
				}
				!matches!(status, Some(Ok(_)))
			}
		}
	}
	/// Sample failures before reconciliation waits on another target's startup.
	/// Connection loss is already known by the session-owned worker. Restoring
	/// a sibling must not hide that fact from the embedding. A worker whose row
	/// `intent` has since changed speaks for no row there, but its own failed
	/// cleanup still counts, as it does in reconciliation.
	pub(super) fn append_status(&self, intent: &workspace::Intent, report: &mut MembershipReport) {
		let desired = self.desired(intent);
		for (target, entry) in &self.entries {
			if let Worker::Running(membership) = &entry.worker
				&& let Some(result) = membership.retirement_status()
			{
				if let Err(error) = result {
					report.failures.push((target.clone(), error));
				}
				continue;
			}
			if desired.get(&target.key()).is_none_or(|row| !row.matches(&entry.origin)) {
				continue;
			}
			let membership = match &entry.worker {
				Worker::Refused(failure) => {
					report.failures.push((target.clone(), failure.clone()));
					continue;
				}
				Worker::Running(membership) => membership,
			};
			match membership.status() {
				Some(Err(error)) => report.failures.push((target.clone(), error)),
				Some(Ok(())) => report.ready += 1,
				None => {}
			}
		}
	}
	/// The rows of `intent` that want a worker. One temporary index borrows row
	/// identities. Comparing every worker with every payload row would make
	/// each chat update quadratic.
	fn desired<'a>(&self, intent: &'a workspace::Intent) -> BTreeMap<(Kind, &'a str), Desired<'a>> {
		let mut desired = BTreeMap::new();
		for row in intent.directories.as_slice() {
			if self.kinds.directories
				&& Origin::directory(row).is_some()
				&& let Some(id) = row.id.text().as_str()
			{
				desired.insert((Kind::Directory, id), Desired::Directory(row));
			}
		}
		for row in intent.conversations.as_slice() {
			if let workspace::Conversation::Direct(row) = row
				&& self.kinds.directs
				&& Origin::direct(row).is_some()
				&& let Some(id) = row.id.text().as_str()
			{
				desired.insert((Kind::Direct, id), Desired::Direct(row));
			}
			if let workspace::Conversation::Room(row) = row
				&& self.kinds.rooms
				&& row.requests_membership()
				&& row.source.is_some()
				&& let Some(directory) = workspace::RoomNickname::directory(intent, &row.directory)
				&& workspace::RoomNickname::settled(directory)
				&& let Some(id) = row.id.text().as_str()
			{
				desired.insert((Kind::Room, id), Desired::Room(row, directory));
			}
		}
		desired
	}
	/// Whether a row one of the failures in `report` was reconciled from in
	/// `then` asks for another worker in `now`. A worker's own writes to its
	/// row, such as its callback, change no request.
	pub(super) fn outrun(&self, then: &workspace::Intent, now: &workspace::Intent, report: &MembershipReport) -> bool {
		let (then, now) = (self.desired(then), self.desired(now));
		report.failures.iter().any(|(target, _)| {
			let asked = |rows: &BTreeMap<_, Desired<'_>>| rows.get(&target.key()).and_then(|row| row.origin().ok());
			asked(&then) != asked(&now)
		})
	}
	/// Pass the latest admitted intent. Every new worker independently checks its
	/// exact source and selection before installing or dispatching. Cancellation
	/// of this observer leaves each already-inserted worker in this registry.
	pub async fn reconcile(
		&mut self,
		session: &Session<P>,
		intent: &workspace::Intent,
		locator: &str,
		entropy: &mut dyn crate::entropy::Entropy,
		mut receive: impl FnMut(&MembershipTarget) -> MembershipReceiver,
	) -> MembershipReport {
		let mut report = MembershipReport::default();
		let desired = self.desired(intent);
		// Only one bounded identifier is copied across a retirement await.
		loop {
			let obsolete = self
				.entries
				.iter()
				.find(|(target, entry)| {
					!report.failures.iter().any(|(failed, _)| failed == *target)
						&& desired.get(&target.key()).is_none_or(|row| !row.matches(&entry.origin))
				})
				.map(|(target, _)| target.clone());
			let Some(target) = obsolete else { break };
			let Some(entry) = self.entries.get_mut(&target) else {
				// The failure keeps the target out of the next selection above.
				report
					.failures
					.push((target, Error::closed("membership left the registry before retirement")));
				continue;
			};
			if let Worker::Running(membership) = &mut entry.worker
				&& let Err(error) = membership.close().await
			{
				report.failures.push((target, error));
				continue;
			}
			self.entries.remove(&target);
		}
		self.entries.retain(|_, entry| match &entry.worker {
			Worker::Refused(_) => true,
			Worker::Running(membership) => membership.is_active(),
		});
		// A seat is over once its worker is gone. Clearing it changes the rows
		// a new worker checks itself against, so they are taken as they stand.
		let left = self.left_rooms(intent);
		let mut cleared = None;
		if !left.is_empty() {
			match self.clear_left_seats(session).await {
				Ok(intent) => cleared = Some(intent),
				Err(error) => report
					.failures
					.extend(left.into_iter().map(|target| (target, error.clone()))),
			}
		}
		let intent = cleared.as_ref().unwrap_or(intent);
		for ((kind, id), row) in self.desired(intent) {
			let target = match kind {
				Kind::Discovery => unreachable!("discovery has an independent observation owner"),
				Kind::Directory => MembershipTarget::Directory(id.into()),
				Kind::Room => MembershipTarget::Room(id.into()),
				Kind::Direct => MembershipTarget::Direct(id.into()),
			};
			if report.failures.iter().any(|(failed, _)| failed == &target) {
				continue;
			}
			if let std::collections::btree_map::Entry::Vacant(entry) = self.entries.entry(target.clone()) {
				let origin = match row.origin() {
					Ok(origin) => origin,
					Err(error) => {
						report.failures.push((target, error));
						continue;
					}
				};
				let mut receiver = receive(&target);
				let membership = match row {
					Desired::Direct(row) => {
						session
							.supervise_direct(row, entropy, move |verb, arguments, delivering, origin| {
								receiver(MembershipEvent::Direct {
									verb,
									arguments,
									delivering,
									origin,
								})
							})
							.await
					}
					Desired::Directory(row) => {
						session
							.supervise_directory(row, locator, entropy, move |arguments, delivering, origin| {
								receiver(MembershipEvent::Notification {
									arguments,
									delivering,
									origin,
								})
								.map(|_| ())
							})
							.await
					}
					Desired::Room(row, _) => {
						session
							.supervise_room(row, intent, entropy, move |arguments, origin| {
								receiver(MembershipEvent::Notification {
									arguments,
									delivering: None,
									origin,
								})
								.map(|_| ())
							})
							.await
					}
				};
				match membership {
					Ok(membership) => {
						entry.insert(Entry {
							origin,
							worker: Worker::Running(membership),
						});
					}
					Err(error) => {
						if stands(&error) {
							entry.insert(Entry {
								origin,
								worker: Worker::Refused(error.clone()),
							});
						}
						report.failures.push((target, error));
						continue;
					}
				}
			}
			self.readiness(&target, &mut report).await;
		}
		report
	}
	async fn readiness(&self, target: &MembershipTarget, report: &mut MembershipReport) {
		let Some(entry) = self.entries.get(target) else {
			report.failures.push((
				target.clone(),
				Error::closed("membership left the registry before readiness"),
			));
			return;
		};
		let membership = match &entry.worker {
			Worker::Refused(failure) => {
				report.failures.push((target.clone(), failure.clone()));
				return;
			}
			Worker::Running(membership) => membership,
		};
		if let Some(Err(error)) = membership.status() {
			// A standing refusal waits for an explicit retry or a changed row,
			// and a throttled start keeps the delay its advice named. This
			// wake reattempts any other failure.
			let throttled = error.admission_retry().is_some();
			if !stands(&error) && !throttled {
				membership.retry();
			}
		}
		// A successful retirement is an ordinary lifetime transition. Its
		// existing completion barrier retains actual cleanup failures.
		tokio::select! {
			biased;
			ended = membership.ended() => {
				if let Err(error) = ended {
					report.failures.push((target.clone(), error));
				}
			},
			ready = membership.ready() => match ready {
				Ok(()) => report.ready += 1,
				Err(error) => report.failures.push((target.clone(), error)),
			},
		}
	}
	/// A failed close keeps exact worker custody here. Retrying this method
	/// resumes those barriers. Successful sibling closures are already retired.
	pub async fn close(&mut self) -> Result<()> {
		let mut result: Result<()> = Ok(());
		for (target, entry) in &mut self.entries {
			let Worker::Running(membership) = &mut entry.worker else {
				continue;
			};
			let closed = membership.close().await;
			crate::cleanup::retain(
				&mut result,
				closed.map_err(|error| error.with_context(format!("closing {target:?} membership"))),
			);
		}
		self.entries
			.retain(|_, entry| matches!(&entry.worker, Worker::Running(membership) if membership.is_active()));
		result
	}
}
