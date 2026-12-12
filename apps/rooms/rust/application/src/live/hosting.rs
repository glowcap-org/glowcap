//! What one session hosts: the live objects its attached processes open.
//!
//! A process opens an object of a kind, sends it changes, makes shares of
//! it, and withdraws it. An object's kind says what each number it names
//! is: a control, or another object. An object may be opened under a number
//! of another, and a share of an object leads to each object under it by
//! the numbers its sends show, each as that share shows it. A number may
//! instead link an object the same process opened alone, which it reaches
//! the same way without keeping: each object lasts as it would unlinked, and
//! the link ends with either. A call to a control waits for the process to
//! take it and settle it.
//!
//! The table holds what its session reaches each row by: who a process is
//! and the one attached as it, where a follower's sends go, where a call's
//! outcome goes, the link a share is named by, and the reference a reader
//! holds for what a number reaches. It hands each back when its row ends, so
//! the session keeps no table of its own beside this one.
//!
//! The grant alone says whether a process's access is paused, so the table
//! keeps no copy of it. The session reads the grant before it follows or
//! calls for a reader and when its grants change, and says here what it
//! found.
//!
//! An access that asks to host is given a place. The first to attach there
//! is its process, and the session says whether what asks later is that
//! one. A process whose connection ended is gone.
//!
//! A closed object stays followable for a bounded time and count. One with
//! an open object under it stays while that one is open. A process that
//! goes away leaves its objects closed as lost, and is remembered while one
//! is kept, so revoking its access still withdraws them. One whose access
//! is revoked takes them with it.
//!
//! The table does no I/O. A change to it answers what its session then does:
//! the sends owed to followers, the followers and shares that ended, and the
//! calls refused. A time is milliseconds on the session's clock.
use super::{
	FollowerId, Held, Share,
	hosted::{Hosted, Refused, Sends},
	kind::Kind,
	plain::{self, NotPlain},
};
use alloc::{boxed::Box, collections::BTreeMap, vec::Vec};

mod answers;
mod bindings;
mod calls;
mod lifetime;
mod readers;
mod retention;
mod shares;
#[cfg(test)]
mod tests;

pub use answers::{Access, Delivery, Effects, Reach, Refusal};
use bindings::Bindings;
use calls::Calls;
pub use calls::{Call, MAX_CALL_BYTES, MAX_CALL_MS, MAX_CALLS};
pub use lifetime::ShareLifetime;

/// The most places one session gives processes, one under an access.
pub const MAX_PROCESSES: usize = 16;
/// The most open objects one session hosts.
pub const MAX_OPEN: usize = 64;
/// The most closed objects kept when they have no open descendants.
pub const MAX_KEPT: usize = 64;
/// The total resident bound also counts closed ancestors of open objects.
pub const MAX_RESIDENT: usize = MAX_OPEN + MAX_KEPT;
/// How long a closed object is kept.
pub const KEEP_MS: u64 = 60 * 60 * 1000;
/// The most shares of one object.
pub const MAX_SHARES: usize = 8;
/// The most follows of everything one session hosts. With the sends one
/// follower may leave unsettled, it bounds what a session waits on.
pub const MAX_FOLLOWS: usize = 1024;
/// The most of them one share holds, whoever follows through it and over
/// however many connections. A session is full when as many shares as one
/// object may have are each followed that far.
pub const MAX_SHARE_FOLLOWS: usize = MAX_FOLLOWS / MAX_SHARES;
/// The most follows one connection holds, as many as one session follows
/// for all its views. A session that follows within its own bound never
/// meets it.
pub const MAX_CONNECTION_FOLLOWS: usize = crate::live::following::MAX_FOLLOWS;
/// How deep objects open under one another, the first counted.
pub const MAX_DEPTH: usize = 8;
/// The most references one share keeps for one object. Reaching it forgets
/// those for numbers the share no longer shows.
pub const MAX_REFERENCES: usize = 512;
/// The most links one session holds, as many as the objects it may hold. A
/// link past it is refused, and the record goes on without it.
pub const MAX_LINKS: usize = MAX_RESIDENT;

/// What a session reaches the table's rows by. Each is opaque here.
pub trait Handles {
	/// Who a process is: the access it hosts under, and what the session
	/// reaches its place by.
	type Process;
	/// The one attached as a process: what the session tells its requests
	/// from another's by, and where its calls go.
	type Attached;
	/// Where a follower's sends go.
	type Inbox: Clone;
	/// Where a call's outcome goes.
	type Answer;
	/// What names a share to its readers.
	type Link;
	/// What a reader holds for what a number of an object reaches.
	type Reference: Clone;
	/// What a process names a share by, so a later share by the same name
	/// replaces it under the same link.
	type Name: Eq;
}

macro_rules! id {
	($($name:ident),+) => {$(
		#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
		pub struct $name(pub u64);
	)+};
}
id!(ProcessId, ObjectId, ShareId, CallId);

impl Entry {
	/// Note when the object closed. True the one time it does.
	fn stamp(&mut self, now: u64) -> bool {
		let closed = self.closed_at.is_none() && self.object.closed();
		if closed {
			self.closed_at = Some(now);
		}
		closed
	}
}
struct Entry {
	object: Box<dyn Hosted>,
	/// The process that opened it.
	owner: ProcessId,
	/// The object whose withdrawal also withdraws this one.
	parent: Option<ObjectId>,
	closed_at: Option<u64>,
}

/// What a slot reaches. An owned object goes when its parent goes, while a
/// link to an object it did not open alters neither object's lifetime.
enum Child {
	Owned(ObjectId),
	Linked(ObjectId),
}

impl Child {
	fn object(&self) -> ObjectId {
		match self {
			Self::Owned(object) | Self::Linked(object) => *object,
		}
	}
}

struct Shared<H: Handles> {
	lifetime: Option<lifetime::Observation<H::Answer>>,
	object: ObjectId,
	shown: Share,
	named: Option<H::Name>,
	link: H::Link,
}

struct Follower<H: Handles> {
	/// The share it came through.
	share: ShareId,
	via: Reach,
	inbox: H::Inbox,
}

/// One access's place: who hosts under it, how far that has got, and the
/// calls that wait for it.
struct Place<H: Handles> {
	who: H::Process,
	phase: Phase<H>,
	calls: Calls<H::Answer>,
}
enum Phase<H: Handles> {
	/// Its access asked to host, and nothing has attached. It holds nothing.
	Placed,
	Attached(H::Attached),
	/// Its connection ended. It is kept while an object it opened is.
	Gone,
}
impl<H: Handles> Place<H> {
	fn gone(&self) -> bool {
		matches!(self.phase, Phase::Gone)
	}
}

pub struct Hosting<H: Handles> {
	kinds: Vec<Kind>,
	processes: BTreeMap<ProcessId, Place<H>>,
	objects: BTreeMap<ObjectId, Entry>,
	/// The object each linked number reaches, by the object that names it.
	children: BTreeMap<(ObjectId, Held), Child>,
	shares: BTreeMap<ShareId, Shared<H>>,
	followers: BTreeMap<(ObjectId, FollowerId), Follower<H>>,
	/// The reference minted for each number a send has shown through a
	/// share, so one is made for a share and not for each of its followers.
	references: BTreeMap<ObjectId, Bindings<H::Reference>>,
	/// The next identity of any sort. None is used twice.
	next: u64,
}

impl<H: Handles> Hosting<H> {
	/// A table that opens objects of `kinds` and no other.
	pub fn new(kinds: Vec<Kind>) -> Self {
		Self {
			kinds,
			processes: BTreeMap::new(),
			objects: BTreeMap::new(),
			children: BTreeMap::new(),
			shares: BTreeMap::new(),
			followers: BTreeMap::new(),
			references: BTreeMap::new(),
			next: 0,
		}
	}
	fn mint(&mut self) -> u64 {
		let id = self.next;
		self.next += 1;
		id
	}

	/// How many more places there are.
	pub fn vacancies(&self) -> usize {
		MAX_PROCESSES - self.processes.values().filter(|held| !held.gone()).count()
	}
	/// The place of the access `is` picks, or a new one for the process
	/// `who` makes. An access has one place, so asking again answers the
	/// same one. With no place left, the one that has waited longest with
	/// nothing attached is given up. `who` is asked only for a new place,
	/// and the session is full when it makes none.
	pub fn place(
		&mut self,
		is: impl Fn(&H::Process) -> bool,
		who: impl FnOnce() -> Option<H::Process>,
	) -> Result<(ProcessId, &H::Process), Refusal> {
		let id = match self.which(&is) {
			Some((id, _)) => id,
			None => self.placed(who)?,
		};
		// The place was found or made just above.
		let held = self.processes.get(&id).ok_or(Refusal::Process)?;
		Ok((id, &held.who))
	}
	fn placed(&mut self, who: impl FnOnce() -> Option<H::Process>) -> Result<ProcessId, Refusal> {
		let waiting = match self.vacancies() {
			0 => {
				let mut placed = self.processes.iter();
				let waiting = placed.find(|(_, held)| matches!(held.phase, Phase::Placed));
				Some(*waiting.ok_or(Refusal::Full)?.0)
			}
			_ => None,
		};
		let who = who().ok_or(Refusal::Full)?;
		if let Some(waiting) = waiting {
			self.processes.remove(&waiting);
		}
		let id = ProcessId(self.mint());
		let place = Place {
			who,
			phase: Phase::Placed,
			calls: Calls::default(),
		};
		self.processes.insert(id, place);
		Ok(id)
	}
	/// Attach at a place as its process. The first to attach is the process
	/// until it is gone, and it attaches again to change what the session
	/// holds for it. `is` says whether the one attached is the one that
	/// asks now, and `attached` is made only when the table takes it.
	pub fn attach(
		&mut self,
		process: ProcessId,
		is: impl FnOnce(&H::Attached) -> bool,
		attached: impl FnOnce() -> H::Attached,
	) -> Result<(), Refusal> {
		let held = self.processes.get_mut(&process).ok_or(Refusal::Process)?;
		match &held.phase {
			Phase::Placed => {}
			Phase::Attached(now) if is(now) => {}
			Phase::Attached(_) => return Err(Refusal::Attached),
			Phase::Gone => return Err(Refusal::Process),
		}
		held.phase = Phase::Attached(attached());
		Ok(())
	}
	/// Whether what asks now at a place is its process. `is` says whether
	/// the one attached there is the one that asks.
	pub fn asks(&self, process: ProcessId, is: impl FnOnce(&H::Attached) -> bool) -> Result<(), Refusal> {
		match self.attached(process) {
			Some(now) if is(now) => Ok(()),
			Some(_) => Err(Refusal::Attached),
			None => Err(Refusal::Process),
		}
	}
	/// The one attached as a process.
	pub fn attached(&self, process: ProcessId) -> Option<&H::Attached> {
		match &self.processes.get(&process)?.phase {
			Phase::Attached(now) => Some(now),
			Phase::Placed | Phase::Gone => None,
		}
	}
	/// The link a share is reached by.
	pub fn link_of(&self, share: ShareId) -> Option<&H::Link> {
		self.shares.get(&share).map(|shared| &shared.link)
	}
	/// The place `is` picks, of those whose process is not gone.
	pub fn which(&self, is: impl Fn(&H::Process) -> bool) -> Option<(ProcessId, &H::Process)> {
		let mut placed = self.processes.iter().filter(|(_, held)| !held.gone());
		let picked = placed.find(|(_, held)| is(&held.who));
		picked.map(|(id, held)| (*id, &held.who))
	}
	/// Whether no access has a place.
	pub fn idle(&self) -> bool {
		self.processes.is_empty()
	}
	/// Every place and who holds it, attached or not, gone or not.
	pub fn places(&self) -> impl Iterator<Item = (ProcessId, &H::Process)> {
		self.processes.iter().map(|(id, held)| (*id, &held.who))
	}
	/// The process that opened an object, attached or gone.
	pub fn opener(&self, object: ObjectId) -> Option<(ProcessId, &H::Process)> {
		let owner = self.objects.get(&object)?.owner;
		Some((owner, &self.processes.get(&owner)?.who))
	}
	/// Whether this object still accepts work from its owning process.
	pub fn is_open(&self, object: ObjectId) -> bool {
		self.objects.get(&object).is_some_and(|entry| entry.closed_at.is_none())
	}
	/// A reader arrived at an object, and the session found the access of
	/// the process that opened it so. A paused process's objects admit no
	/// reader. One whose access ended has everything it opened withdrawn, so
	/// what the reader asks next finds nothing.
	pub fn admit(&mut self, object: ObjectId, found: Access, out: &mut Effects<H>) -> Result<(), Refusal> {
		let Some(owner) = self.objects.get(&object).map(|entry| entry.owner) else {
			return Ok(());
		};
		self.found(owner, found, out);
		match found {
			Access::Paused => Err(Refusal::Paused),
			Access::Active | Access::Ended => Ok(()),
		}
	}
	/// What the session found when it read a process's access. A paused
	/// process is not gone, and the calls it holds are refused, for it can
	/// settle none. One whose access ended has everything it opened
	/// withdrawn and gives up its place, whether it is attached or gone.
	pub fn found(&mut self, process: ProcessId, found: Access, out: &mut Effects<H>) {
		match found {
			Access::Active => {}
			Access::Paused => self.paused(process, out),
			Access::Ended => self.revoke(process, out),
		}
	}
	fn paused(&mut self, process: ProcessId, out: &mut Effects<H>) {
		if let Ok(held) = self.process(process) {
			held.calls.refuse(|_, _| true, &Refusal::Paused, &mut out.refused);
		}
	}
	/// The process's connection ended. Each object it left open closes as
	/// lost and is kept as any closed object is. One that cannot close is
	/// withdrawn.
	pub fn gone(&mut self, process: ProcessId, now: u64, out: &mut Effects<H>) {
		let Ok(left) = self.process(process) else {
			return;
		};
		left.phase = Phase::Gone;
		left.calls.refuse(|_, _| true, &Refusal::Gone, &mut out.refused);
		for id in self.opened(process) {
			let Some(entry) = self.objects.get_mut(&id) else {
				continue;
			};
			if entry.closed_at.is_some() {
				continue;
			}
			let mut sends = Sends::default();
			let lost = entry.object.lose(&mut sends);
			let closed = entry.stamp(now);
			if lost == Ok(true) {
				self.revalidate(id);
			}
			self.sent(id, sends, out);
			// An object that cannot close has no one left to close it.
			if lost.is_err() || !closed {
				self.remove(id, out);
			} else {
				self.end_lifetimes(id, out);
			}
		}
		self.keep(None, out);
		self.forget();
	}
	fn revoke(&mut self, process: ProcessId, out: &mut Effects<H>) {
		for id in self.opened(process) {
			if self.objects.contains_key(&id) {
				self.remove(id, out);
			}
		}
		self.processes.remove(&process);
	}
	/// The session is closing. Each call is refused as one to a session
	/// that stopped hosting, everything is withdrawn, and no process stays
	/// attached.
	pub fn close(&mut self, out: &mut Effects<H>) {
		for held in self.processes.values_mut() {
			held.calls.refuse(|_, _| true, &Refusal::Closed, &mut out.refused);
		}
		while let Some(id) = self.objects.keys().next().copied() {
			self.remove(id, out);
		}
		self.processes.clear();
	}
	fn opened(&self, process: ProcessId) -> Vec<ObjectId> {
		let owned = self.objects.iter().filter(|(_, entry)| entry.owner == process);
		owned.map(|(id, _)| *id).collect()
	}
	/// Forget each process that went away and has nothing kept.
	fn forget(&mut self) {
		let objects = &self.objects;
		self.processes
			.retain(|id, held| !held.gone() || objects.values().any(|entry| entry.owner == *id));
	}

	/// Open an object of the kind named `kind` from a whole state in that
	/// kind's encoding, alone or under a number of an object the process
	/// opened.
	pub fn open(
		&mut self,
		process: ProcessId,
		kind: &str,
		state: &[u8],
		under: Option<(ObjectId, Held)>,
		now: u64,
		out: &mut Effects<H>,
	) -> Result<ObjectId, Refusal> {
		self.process(process)?;
		if let Some((parent, held)) = under {
			self.owned(process, parent)?;
			if self.child(parent, held).is_some() {
				return Err(Refusal::Occupied);
			}
			if self.ancestors(parent).count() == MAX_DEPTH {
				return Err(Refusal::Deep);
			}
		}
		let parent = under.map(|(parent, _)| parent);
		let evict = self.room_to_open(parent)?;
		let known = self.kinds.iter().find(|known| known.word() == kind);
		let object = known.ok_or(Refusal::NoKind)?.open(state).map_err(Refusal::Hosted)?;
		if !object.closed() && self.open_count() == MAX_OPEN {
			return Err(Refusal::Full);
		}
		let id = ObjectId(self.mint());
		let mut entry = Entry {
			object,
			owner: process,
			parent,
			closed_at: None,
		};
		entry.stamp(now);
		let closed = entry.closed_at.is_some();
		if let Some(evict) = evict {
			self.remove(evict, out);
		}
		self.objects.insert(id, entry);
		if let Some(slot) = under {
			self.children.insert(slot, Child::Owned(id));
		}
		if closed {
			self.keep(Some(id), out);
		}
		Ok(id)
	}
	/// Apply a change in the kind's encoding. A refusal changes nothing.
	pub fn change(
		&mut self,
		process: ProcessId,
		object: ObjectId,
		change: &[u8],
		now: u64,
		out: &mut Effects<H>,
	) -> Result<(), Refusal> {
		let entry = self.owned(process, object)?;
		let mut sends = Sends::default();
		let applied = entry.object.change(change, &mut sends);
		let closed = entry.stamp(now);
		if applied == Ok(true) {
			self.revalidate(object);
		}
		self.sent(object, sends, out);
		if closed {
			self.end_lifetimes(object, out);
			self.keep(None, out);
		}
		applied.map(|_| ()).map_err(Refusal::Hosted)
	}
	/// Link a number of `object` to `target`, both opened by `process`, so a
	/// share of `object` reaches `target` by that number once a send shows it.
	pub fn link(&mut self, process: ProcessId, object: ObjectId, held: Held, target: ObjectId) -> Result<(), Refusal> {
		self.owned(process, target)?;
		self.owned(process, object)?;
		if object == target {
			return Err(Refusal::Object);
		}
		if self.child(object, held).is_some() {
			return Err(Refusal::Occupied);
		}
		if self
			.children
			.values()
			.filter(|child| matches!(child, Child::Linked(_)))
			.count()
			== MAX_LINKS
		{
			return Err(Refusal::Full);
		}
		self.children.insert((object, held), Child::Linked(target));
		Ok(())
	}
	/// Withdraw an object and every object under it. Their shares end, their
	/// followers are let go, and the calls to them are refused.
	pub fn withdraw(&mut self, process: ProcessId, object: ObjectId, out: &mut Effects<H>) -> Result<(), Refusal> {
		self.owned(process, object)?;
		self.remove(object, out);
		self.keep(None, out);
		Ok(())
	}

	/// Take at most `most` of the calls waiting for a process.
	pub fn calls(&mut self, process: ProcessId, most: usize) -> Result<Vec<Call>, Refusal> {
		Ok(self.process(process)?.calls.take(most))
	}
	/// A call its process took could not be sent to it. It is refused as a
	/// call to a process that has gone.
	pub fn unsent(&mut self, process: ProcessId, call: CallId, out: &mut Effects<H>) {
		let answer = self.process(process).ok().and_then(|held| held.calls.settle(call));
		out.refused.extend(answer.map(|answer| (answer, Refusal::Gone)));
	}
	/// Forget a call its process answered, and hand back where the answer
	/// goes. The answer is the call's outcome in the kind's encoding, or the
	/// one plain line that refuses it. An answer past a call's bound, or a
	/// line that is not plain, is refused and the call stays held.
	pub fn settle(
		&mut self,
		process: ProcessId,
		call: CallId,
		answer: Result<&[u8], &str>,
	) -> Result<H::Answer, Refusal> {
		let held = self.process(process)?;
		match answer {
			Ok(outcome) => Call::fits(outcome.len())?,
			Err(line) => plain::check(line, MAX_CALL_BYTES).map_err(|not| match not {
				NotPlain::Size => Refusal::Size,
				NotPlain::Text => Refusal::Line,
			})?,
		}
		held.calls.settle(call).ok_or(Refusal::Call)
	}

	/// The object a number of `object` reaches: one opened under it or one
	/// it links.
	pub fn child(&self, object: ObjectId, held: Held) -> Option<ObjectId> {
		self.children.get(&(object, held)).map(Child::object)
	}
	pub fn kind(&self, object: ObjectId) -> Option<&'static str> {
		self.objects.get(&object).map(|entry| entry.object.kind())
	}
	/// An attached process.
	fn process(&mut self, process: ProcessId) -> Result<&mut Place<H>, Refusal> {
		let held = self.processes.get_mut(&process);
		let attached = held.filter(|held| matches!(held.phase, Phase::Attached(_)));
		attached.ok_or(Refusal::Process)
	}
	fn owned(&mut self, process: ProcessId, object: ObjectId) -> Result<&mut Entry, Refusal> {
		self.process(process)?;
		let entry = self.objects.get_mut(&object);
		entry.filter(|entry| entry.owner == process).ok_or(Refusal::Object)
	}
	/// An object and then each object it was opened under, the nearest first.
	fn ancestors(&self, object: ObjectId) -> impl Iterator<Item = ObjectId> + '_ {
		core::iter::successors(Some(object), |at| self.objects.get(at)?.parent)
	}
	/// An object and every object under it.
	fn subtree(&self, root: ObjectId) -> Vec<ObjectId> {
		let within = |id: &ObjectId| self.ancestors(*id).any(|at| at == root);
		self.objects.keys().copied().filter(within).collect()
	}
	fn sent(&mut self, object: ObjectId, sends: Sends, out: &mut Effects<H>) {
		for follower in sends.dropped {
			let held = self.followers.remove(&(object, follower));
			out.dropped
				.extend(held.map(|held| (held.inbox, Refusal::Hosted(Refused::Unsent))));
		}
		out.sends.extend(sends.sends.into_iter().map(|send| (object, send)));
	}
	fn remove(&mut self, root: ObjectId, out: &mut Effects<H>) {
		let gone = self.subtree(root);
		self.objects.retain(|id, _| !gone.contains(id));
		self.forget_targets(&gone);
		self.children
			.retain(|(object, _), target| !gone.contains(object) && !gone.contains(&target.object()));
		let on_gone = self.shares.iter().filter(|(_, shared)| gone.contains(&shared.object));
		let ended: Vec<ShareId> = on_gone.map(|(id, _)| *id).collect();
		self.end(
			|share, object| ended.contains(&share) || gone.contains(&object),
			&Refusal::Object,
			out,
		);
		for id in ended {
			if let Some(link) = self.remove_share(id, out) {
				out.withdrawn.push(link);
			}
		}
		self.forget();
	}
	/// Let go each follower, forget each reference, and refuse each call
	/// `ended` picks by the share it came through and the object it is on.
	fn end(&mut self, ended: impl Fn(ShareId, ObjectId) -> bool, why: &Refusal, out: &mut Effects<H>) {
		let through = self
			.followers
			.iter()
			.filter(|((object, _), held)| ended(held.share, *object));
		let let_go: Vec<(ObjectId, FollowerId)> = through.map(|(key, _)| *key).collect();
		for (object, follower) in let_go {
			let inbox = self.let_go(object, follower);
			out.dropped.extend(inbox.map(|inbox| (inbox, why.clone())));
		}
		self.forget_bindings(&ended);
		for process in self.processes.values_mut() {
			process.calls.refuse(&ended, why, &mut out.refused);
		}
	}
}
