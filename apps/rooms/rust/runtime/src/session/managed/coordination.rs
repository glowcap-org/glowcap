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
mod leaving;
mod readiness;
pub(in crate::session::managed) use leaving::Leaving;
use std::{cell::RefCell, rc::Rc};
mod report;
mod target;
pub(in crate::session::managed) use readiness::Progress;
use target::Kind;
pub use target::{MembershipTarget, Place, Retired};
#[cfg(test)]
mod tests;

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
	/// The latest generation of a person's act the session has answered,
	/// for each row it answered one. An act on a row is a retry or a change,
	/// and each takes the next generation (`Refresh::act`). The row's
	/// membership has settled since the act was taken, so `ready` and
	/// `failures` hold its outcome. It is state, so a newer report that
	/// replaces this one still holds every answer.
	pub answered: BTreeMap<String, u64>,
	/// The row ids whose act the session has taken and not yet answered, so
	/// every page shows that press busy.
	pub retrying: Vec<String>,
	/// `answered`, for each failed leave's own id (`MembershipTarget::Leave`).
	pub leaves_answered: BTreeMap<String, u64>,
	/// `retrying`, for each failed leave's own id.
	pub leaves_retrying: Vec<String>,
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
	place: Place,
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
	/// Retired workers until their leave settles, each reporting a failure
	/// under its `MembershipTarget::Leave`. They stay apart from their row,
	/// so its next worker starts at once. The session shares this set with
	/// the person's retry, which asks it which leaves failed.
	leaving: Rc<RefCell<Leaving<P>>>,
	kinds: MembershipKinds,
}
impl<P: Tasks> Default for Memberships<P> {
	fn default() -> Self {
		Self {
			entries: BTreeMap::new(),
			leaving: Rc::default(),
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
	/// The leaving set, shared with the session so the person's retry reads
	/// which leaves failed from it.
	pub(in crate::session::managed) fn leaving(&self) -> Rc<RefCell<Leaving<P>>> {
		self.leaving.clone()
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
	fn place(&self) -> Place {
		let text = |id: &workspace::Id| id.text().as_str().unwrap_or_default().to_owned();
		match self {
			Self::Direct(row) => Place::Direct {
				directory: text(&row.directory),
				peer: text(&row.peer),
			},
			Self::Directory(row) => Place::Directory {
				directory: text(&row.id),
			},
			Self::Room(row, _) => Place::Room {
				directory: text(&row.directory),
				room: row.name.text().as_str().unwrap_or_default().to_owned(),
			},
		}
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
	/// here holds it. A refused start is dropped so the next reconciliation
	/// starts it again, and a failed worker retries in place. Every other
	/// membership keeps waiting for its own retry. A leave the row's earlier
	/// membership left is its own target. Answers whether a membership
	/// retries.
	pub(super) fn retry(&mut self, id: &str) -> bool {
		let mut retried = false;
		for target in [
			MembershipTarget::Directory(id.into()),
			MembershipTarget::Room(id.into()),
			MembershipTarget::Direct(id.into()),
		] {
			retried |= self.retry_target(&target);
		}
		retried
	}
	/// The person's retry of leave `id` after it failed. Answers whether it
	/// tries again.
	pub(super) fn retry_leave(&mut self, id: &str) -> bool {
		self.leaving.borrow_mut().retry(id)
	}
	/// The person dismissed leave `id`'s failure, so it is given up.
	pub(super) fn dismiss_leave(&mut self, id: &str) {
		self.leaving.borrow_mut().dismiss(id);
	}
	/// Whether leave `id` is still under way, so the person's retry of it
	/// waits for the report that settles it.
	pub(super) fn leave_pending(&self, id: &str) -> bool {
		self.leaving.borrow().pending(id)
	}
	/// Resolves once a leave ends an attempt the last pass did not take.
	pub(super) fn leave_ended(&self) -> impl std::future::Future<Output = ()> + 'static {
		self.leaving.borrow().ended()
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
				let failed = membership.retirement_status().is_none() && matches!(membership.status(), Some(Err(_)));
				if failed {
					membership.retry();
				}
				failed
			}
		}
	}
	/// Sample failures before reconciliation waits on another target's startup.
	/// Connection loss is already known by the session-owned worker. Restoring
	/// a sibling must not hide that fact from the embedding.
	pub(super) fn append_status(&self, report: &mut MembershipReport) {
		self.leaving.borrow().append_status(report);
		for (target, entry) in &self.entries {
			let membership = match &entry.worker {
				Worker::Refused(failure) => {
					report.failures.push((target.clone(), failure.clone()));
					continue;
				}
				Worker::Running(membership) => membership,
			};
			if let Some(result) = membership.retirement_status() {
				if let Err(error) = result {
					report.failures.push((target.clone(), error));
				}
				continue;
			}
			match membership.status() {
				Some(Err(error)) => report.failures.push((target.clone(), error)),
				Some(Ok(())) => report.ready += 1,
				None => {}
			}
		}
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
		receive: impl FnMut(&MembershipTarget) -> MembershipReceiver,
	) -> MembershipReport {
		self.reconcile_answering(session, intent, locator, entropy, receive, (&[], |_, _| {}))
			.await
	}
	/// `reconcile`, for a pass that owes the person an answer for each row in
	/// `owed`. Those rows' workers start first. `progress` hears, with this
	/// registry as it stands then, once the pass has retired or started a
	/// worker, and each target as soon as its own outcome is known, so a
	/// changed row shows its new worker and a retry's answer never waits on a
	/// sibling.
	pub(in crate::session::managed) async fn reconcile_answering(
		&mut self,
		session: &Session<P>,
		intent: &workspace::Intent,
		locator: &str,
		entropy: &mut dyn crate::entropy::Entropy,
		mut receive: impl FnMut(&MembershipTarget) -> MembershipReceiver,
		(owed, mut progress): (&[String], impl FnMut(Progress<'_>, &Self)),
	) -> MembershipReport {
		let mut report = MembershipReport::default();
		// One temporary index borrows row identities. Comparing every worker
		// with every payload row would make each chat update quadratic.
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
		let mut restructured = false;
		{
			let mut leaving = self.leaving.borrow_mut();
			leaving.fold();
			// Each obsolete worker goes to the leaving set without a wait, so the
			// row's next worker starts in this pass. A removed row's leave also
			// gives up a seat its unconfirmed join may hold.
			let obsolete = self
				.entries
				.iter()
				.filter(|(target, entry)| desired.get(&target.key()).is_none_or(|row| !row.matches(&entry.origin)))
				.map(|(target, _)| target.clone())
				.collect::<Vec<_>>();
			for target in obsolete {
				restructured = true;
				let retired = if desired.contains_key(&target.key()) {
					Retired::Changed
				} else {
					Retired::Removed
				};
				if let Some(Entry {
					worker: Worker::Running(membership),
					place,
					..
				}) = self.entries.remove(&target)
				{
					leaving.retire(place, membership, retired);
				}
			}
		}
		self.entries.retain(|_, entry| match &entry.worker {
			Worker::Refused(_) => true,
			Worker::Running(membership) => membership.is_active(),
		});
		let mut desired = desired.into_iter().collect::<Vec<_>>();
		desired.sort_by_key(|((_, id), _)| !owed.iter().any(|owed| owed == id));
		let mut targets = Vec::new();
		for ((kind, id), row) in desired {
			let target = match kind {
				Kind::Discovery | Kind::Leave => unreachable!("only rows' own memberships are desired"),
				Kind::Directory => MembershipTarget::Directory(id.into()),
				Kind::Room => MembershipTarget::Room(id.into()),
				Kind::Direct => MembershipTarget::Direct(id.into()),
			};
			// A leave never ends what a row still asks for. A room holds one
			// seat per connection and a directory one name, and each replaces
			// it when the same connection joins or registers again, so a row's
			// membership takes what an earlier leave of its place would end.
			// Each leave of the place is given up before the row's worker
			// runs: a removed room, directory, or direct conversation that is
			// back under any row id, a changed row's next membership, and a
			// sibling row that names the same place alike.
			self.leaving.borrow_mut().withdraw(&row.place());
			if let std::collections::btree_map::Entry::Vacant(entry) = self.entries.entry(target.clone()) {
				restructured = true;
				let origin = match row.origin() {
					Ok(origin) => origin,
					Err(error) => {
						report.failures.push((target, error));
						continue;
					}
				};
				let place = row.place();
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
							place,
							worker: Worker::Running(membership),
						});
					}
					Err(error) => {
						if stands(&error) {
							entry.insert(Entry {
								origin,
								place,
								worker: Worker::Refused(error.clone()),
							});
						}
						report.failures.push((target, error));
						continue;
					}
				}
			}
			targets.push(target);
		}
		if restructured {
			progress(Progress::Restructured, self);
		}
		self.settle(targets, &mut report, |target, memberships| {
			progress(Progress::Settled(target), memberships)
		})
		.await;
		// Leaves run on while the pass settles, so the report takes how each
		// has ended by now.
		let mut leaving = self.leaving.borrow_mut();
		leaving.fold();
		leaving.append_status(&mut report);
		drop(leaving);
		report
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
		// The person's retry reads the leaving set, so no borrow of it is
		// held while a leave closes.
		let mut closing = self.leaving.borrow_mut().closing();
		closing.close(&mut result).await;
		self.leaving.borrow_mut().keep(closing);
		self.entries
			.retain(|_, entry| matches!(&entry.worker, Worker::Running(membership) if membership.is_active()));
		result
	}
}
