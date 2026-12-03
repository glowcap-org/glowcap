//! What one session follows: the live objects its views show, each a copy
//! apart from the conversation's lines.
//!
//! A view wants the object a line's link names, at a depth, or an object
//! that one opened under a number its copy links. The session follows each
//! wanted object once, however many views want it, and lets it go when the
//! last view does. A follow that stopped says why, and a view
//! shows the line by that: with the last copy, or alone.
//!
//! A host is not trusted. It chooses what it sends, so a copy is held to its
//! kind's bounds and the session to a count of follows. A closed object
//! never changes again, so its copy is kept and its host is told to stop
//! sending. A fresh view of a remembered link revalidates its publication.
//!
//! The table does no I/O. A change to it answers what its session then
//! does: the views to wake and the follows to let go.
use super::{
	Depth, Held, Snapshot,
	followed::{Reading, Retired, Told, Took},
	kind::Kind,
};
use crate::failure::{Failure, FailureCode};
use alloc::{
	collections::{BTreeMap, VecDeque},
	string::String,
	vec::Vec,
};

use core::cell::{Cell, RefCell};

mod admission;
mod bindings;
mod wanted;
use bindings::ParentBinding;
pub use bindings::{ChildStamp, ControlStamp};
pub use wanted::{MAX_UNDER, Opened, Unwanted, Wanted};

#[cfg(test)]
mod tests;

/// The most objects a session follows for its views at once. Each holds one
/// displayed copy and can stage one replacement during a retry, both within
/// the kind's bound.
pub const MAX_FOLLOWS: usize = 64;
/// The most views a session's follows have at once. A page holds a line
/// view and an opened view of one object, and so does a second page, so
/// this is four views of everything the session may follow.
pub const MAX_VIEWS: usize = 4 * MAX_FOLLOWS;
/// Encoded state retained across view reads. Pressure falls back to the
/// ordinary one-view encode so the cache cannot refuse or delay a read.
const MAX_ENCODED_BYTES: usize = 8 * 1024 * 1024;
/// The most stopped follows a session remembers after their last view
/// went: closed copies, and links that name nothing. The oldest goes first.
pub const MAX_REMEMBERED: usize = 64;
/// What the table reaches its session's things by. It never looks inside
/// one.
pub trait Handles {
	/// A reference a send carried beside it. The session asks through a
	/// copy of one to follow the object it names.
	type Reference: Clone;
	/// The work that reaches a link's host, asks to follow, and then waits
	/// for the connection to end. Dropping it stops that work.
	type Asking;
	/// What the session holds once it reached the host: where it asked and
	/// where its sends arrive.
	type Reached;
	/// How the session tells an object's views to read it again. The
	/// table makes one for each follow and drops it with a follow it lets
	/// go, which ends each view's wait.
	type Wake: Clone + Default;
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct FollowId(u64);

/// One host inbox and its callbacks. Views keep their FollowId when this
/// attempt ends, and an older inbox cannot address the replacement.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Attempt {
	id: FollowId,
	serial: u64,
}

/// Why a view cannot have an object.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
	/// This session has no code for the kind, so nothing is followed.
	Kind,
	/// The session follows as many objects, or has as many views, as it may.
	Full,
	/// No such follow.
	Follow,
	/// The session holds no copy of the object a wanted one is under, or
	/// that copy holds no reference by that number.
	Under,
	/// The follow's copy holds no control by that number, or its sends
	/// stopped, so what the copy shows may no longer be so.
	Control,
	/// The session waits on as many calls of controls as it may.
	Calls,
}
impl core::fmt::Display for Refusal {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		f.write_str(match self {
			Self::Kind => "this session follows no live object of that kind",
			Self::Full => "this session is following as much as it can",
			Self::Follow => "this session follows nothing by that name",
			Self::Under => "this session follows no live object that links one by that number",
			Self::Control => "this session holds no such control of a live object it follows",
			Self::Calls => "this session waits on as many calls of controls as it can",
		})
	}
}
impl core::error::Error for Refusal {}
impl From<Refusal> for String {
	fn from(refusal: Refusal) -> Self {
		alloc::format!("{refusal}")
	}
}

/// Why a follow stopped.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Stopped {
	/// The object closed. Its copy is the last there will be.
	Closed,
	/// The link names nothing: the share was withdrawn or never was.
	Gone,
	/// The host could not be reached, did not answer, or went quiet. The
	/// last copy stays, and the next view to want the object asks again.
	Unreachable,
	/// The host answered, and refused the follow or ended it in a line that
	/// names neither a pause nor a link that names nothing. The last copy
	/// stays, and the next view to want the object asks again.
	Refused,
	/// The link's address uses a transport this session does not dial, so
	/// its host was never asked. The last copy stays, and the next view to
	/// want the object asks again.
	Undialed,
	/// The host was not asked yet, as while a connection to it is still
	/// opening. The last copy stays, and the next view to want the object
	/// asks again.
	Opening,
	/// The access the object is hosted under is paused. The last copy
	/// stays, and the next view to want the object asks again.
	Paused,
	/// The host sent something its kind refuses, or named another kind.
	Retired,
}
impl Stopped {
	pub const ALL: [Self; 8] = [
		Self::Closed,
		Self::Gone,
		Self::Unreachable,
		Self::Refused,
		Self::Undialed,
		Self::Opening,
		Self::Paused,
		Self::Retired,
	];
	/// The word a session says to a view for this stop.
	pub const fn word(self) -> &'static str {
		match self {
			Self::Closed => "closed",
			Self::Gone => "gone",
			Self::Unreachable => "unreachable",
			Self::Refused => "refused",
			Self::Undialed => "undialed",
			Self::Opening => "opening",
			Self::Paused => "paused",
			Self::Retired => "retired",
		}
	}
	/// The stop a word names.
	pub fn named(word: &str) -> Option<Self> {
		Self::ALL.into_iter().find(|stopped| stopped.word() == word)
	}
	/// Whether the copy outlives the follow. A view shows the line alone
	/// when it does not.
	fn keeps_copy(self) -> bool {
		matches!(
			self,
			Self::Closed | Self::Unreachable | Self::Refused | Self::Undialed | Self::Opening | Self::Paused
		)
	}
	/// Whether a closed copy or a gone link can stay in the recent list
	/// after its last view goes. A later view revalidates the publication.
	pub const fn remembered(self) -> bool {
		matches!(self, Self::Closed | Self::Gone)
	}
	/// Whether time alone may clear the stop. The session runs no clock for
	/// a follow, so a view that still shows the object asks again after a
	/// wait of its own.
	pub const fn passes(self) -> bool {
		matches!(self, Self::Unreachable | Self::Refused | Self::Opening)
	}
	/// What a host means by the line it refuses a follow with or ends one
	/// with. A line with no code this session knows names a limit of the
	/// host's, which may pass.
	fn said(line: Option<&str>) -> Self {
		match line.and_then(Failure::parse).map(|failure| failure.code) {
			Some(FailureCode::LiveObjectPaused) => Self::Paused,
			Some(FailureCode::LiveObjectGone) => Self::Gone,
			_ => Self::Refused,
		}
	}
}

/// How an ask came to nothing, or a follow lost its host.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Failed<'a> {
	/// The link names nothing its host publishes.
	Nothing,
	/// The host could not be reached, or this session could not ask it.
	Unreached,
	/// The link's address uses a transport this session does not dial.
	Undialed,
	/// The ask was refused before anything was sent, as it is while a
	/// connection to the host is still opening. It committed nothing, and
	/// time alone clears it.
	Opening,
	/// The host was asked and did not answer in time. It may follow on, so
	/// it is told to let go.
	Unanswered,
	/// The host answered and refused, with this line when it gave one.
	Refused(Option<&'a str>),
	/// The connection the follow came over ended.
	Lost,
}

/// Where the session asks to follow an object, and at what depth.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Ask<R> {
	pub via: Via<R>,
	pub depth: Depth,
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Via<R> {
	/// At the host a line's link names.
	Link(String),
	/// Through the reference the copy of the object it is under names it
	/// by.
	Reference(R),
}
struct Follow<H: Handles> {
	key: (Wanted, Option<ParentBinding>),
	attempt: Attempt,
	/// The views that want it. A remembered follow has none.
	views: usize,
	/// The copy. It takes no send once the follow stopped.
	reading: Reading<H::Reference>,
	/// A fresh attempt can receive data before confirming its kind. A
	/// replacement assembles separately while an earlier display is visible.
	replacement: Option<Reading<H::Reference>>,
	/// The bytes the current revision sends to every view at this depth.
	encoded: RefCell<Option<Vec<u8>>>,
	phase: Phase<H>,
	wake: H::Wake,
}
enum Phase<H: Handles> {
	Following {
		asking: H::Asking,
		reached: Option<H::Reached>,
		confirmed: bool,
	},
	Stopped(Stopped),
}

/// What the session holds of a follow it let go.
pub struct Left<H: Handles> {
	pub asking: H::Asking,
	pub reached: Option<H::Reached>,
	/// Whether the host it reached still counts this follower, so it is
	/// told to let go.
	pub unfollow: bool,
}

/// What the session does after a change to the table.
pub struct Effects<H: Handles> {
	/// Objects whose views read them again.
	pub woke: Vec<H::Wake>,
	pub left: Vec<Left<H>>,
	/// Why each copy this change retired was retired, for whoever records
	/// the session's failures.
	pub retired: Vec<Retired>,
}
impl<H: Handles> Default for Effects<H> {
	fn default() -> Self {
		Self {
			woke: Vec::new(),
			left: Vec::new(),
			retired: Vec::new(),
		}
	}
}

/// One object as a view reads it.
#[derive(Clone, Debug, PartialEq)]
pub struct View {
	pub stopped: Option<Stopped>,
	/// A copy accepted by the active attempt. The kept display can appear
	/// while the next attempt is awaiting its own snapshot.
	pub current: Option<ControlStamp>,
	/// The child bindings of the displayed copy, including retained closed copies.
	pub children: Option<ChildStamp>,
	/// The copy as its kind writes a state, or none while there is no copy.
	pub copy: Option<Snapshot<Vec<u8>>>,
}

pub struct Following<H: Handles> {
	kinds: Vec<Kind>,
	next: u64,
	next_attempt: u64,
	follows: BTreeMap<FollowId, Follow<H>>,
	by: BTreeMap<(Wanted, Option<ParentBinding>), FollowId>,
	encoded_bytes: Cell<usize>,
	/// The stopped follows kept though no view wants them, oldest first.
	remembered: VecDeque<FollowId>,
}

impl<H: Handles> Following<H> {
	pub fn new(kinds: Vec<Kind>) -> Self {
		Self {
			kinds,
			next: 0,
			next_attempt: 0,
			follows: BTreeMap::new(),
			by: BTreeMap::new(),
			encoded_bytes: Cell::new(0),
			remembered: VecDeque::new(),
		}
	}
	/// How many more views the session has room for.
	pub fn vacancies(&self) -> usize {
		MAX_VIEWS - self.follows.values().map(|held| held.views).sum::<usize>()
	}
	fn new_attempt(&mut self, id: FollowId) -> Result<Attempt, Refusal> {
		let serial = self.next_attempt;
		self.next_attempt = self.next_attempt.checked_add(1).ok_or(Refusal::Full)?;
		Ok(Attempt { id, serial })
	}
	fn current(&self, attempt: Attempt) -> bool {
		self.follows
			.get(&attempt.id)
			.is_some_and(|held| held.attempt == attempt && matches!(held.phase, Phase::Following { .. }))
	}
	#[cfg(test)]
	fn attempt(&self, id: FollowId) -> Attempt {
		self.follows
			.get(&id)
			.map_or(Attempt { id, serial: 0 }, |held| held.attempt)
	}
	/// Keep what the session holds at a host it reached. A follow that
	/// stopped or went meanwhile hands it back.
	pub fn reached(&mut self, attempt: Attempt, reached: H::Reached) -> Result<(), H::Reached> {
		match self
			.follows
			.get_mut(&attempt.id)
			.filter(|held| held.attempt == attempt)
			.map(|held| &mut held.phase)
		{
			Some(Phase::Following { reached: held, .. }) => {
				*held = Some(reached);
				Ok(())
			}
			_ => Err(reached),
		}
	}
	/// The host answered the ask with the word for the object's kind, or
	/// with something that is no word. A host that names another kind
	/// than the line did follows on, and nothing it sends would be taken.
	pub fn answered(&mut self, attempt: Attempt, kind: Option<&str>, out: &mut Effects<H>) {
		if !self.current(attempt) {
			return;
		}
		let id = attempt.id;
		let Some(held) = self.follows.get_mut(&id) else {
			return;
		};
		let Phase::Following { confirmed, .. } = &mut held.phase else {
			return;
		};
		if *confirmed {
			return;
		}
		if kind != Some(held.key.0.reads_as().as_str()) {
			self.stop(id, Stopped::Retired, true, out);
			out.retired.push(Retired::Named);
			return;
		}
		*confirmed = true;
		let incoming = held.replacement.as_ref().unwrap_or(&held.reading);
		if incoming.copy().current() {
			self.published(id, out);
		}
	}

	/// The ask came to nothing, or the follow lost its host.
	pub fn failed(&mut self, attempt: Attempt, how: Failed<'_>, out: &mut Effects<H>) {
		if !self.current(attempt) {
			return;
		}
		let id = attempt.id;
		let (why, follows) = match how {
			Failed::Nothing => (Stopped::Gone, false),
			Failed::Unreached | Failed::Lost => (Stopped::Unreachable, false),
			Failed::Undialed => (Stopped::Undialed, false),
			Failed::Opening => (Stopped::Opening, false),
			Failed::Unanswered => (Stopped::Unreachable, true),
			Failed::Refused(line) => (Stopped::said(line), false),
		};
		self.stop(id, why, follows, out);
	}
	/// Take what arrived at a follow's inbox: a message, or why it is
	/// none. A refusal is the line the inbox answers with, and a host
	/// lets a follower go that refuses a send.
	pub fn told(
		&mut self,
		attempt: Attempt,
		told: Result<Told<'_, H::Reference>, impl Into<String>>,
		out: &mut Effects<H>,
	) -> Result<(), Retired> {
		let id = attempt.id;
		let held = self
			.follows
			.get_mut(&id)
			.filter(|held| held.attempt == attempt)
			.ok_or(Retired::Ended)?;
		// Nothing that comes after a stop touches the copy the follow kept.
		if matches!(held.phase, Phase::Stopped(_)) {
			return Err(Retired::Ended);
		}
		let incoming = held.replacement.as_mut().unwrap_or(&mut held.reading);
		match incoming.take(told) {
			Ok(Took::Ended(why)) => {
				let why = Stopped::said(Some(why));
				self.stop(id, why, false, out);
			}
			Ok(Took::Moved) => {
				if held.confirmed() {
					self.published(id, out);
				}
			}
			Ok(Took::Page) => {}
			Err(retired) => {
				self.stop(id, Stopped::Retired, false, out);
				out.retired.push(retired.clone());
				return Err(retired);
			}
		}
		Ok(())
	}
	fn published(&mut self, id: FollowId, out: &mut Effects<H>) {
		let Some(held) = self.follows.get_mut(&id) else {
			return;
		};
		if let Some(replacement) = held.replacement.take() {
			held.reading = replacement;
		}
		release_encoding(held.encoded.get_mut(), self.encoded_bytes.get_mut());
		if held.reading.copy().closed() {
			self.stop(id, Stopped::Closed, true, out);
		} else {
			out.woke.push(held.wake.clone());
		}
	}

	/// One view no longer wants an object. The last to go lets a follow
	/// go, unless it stopped in a way worth remembering. A follow the
	/// session already let go, as it does when it closes, has no view.
	pub fn release(&mut self, id: FollowId, out: &mut Effects<H>) {
		let Some(held) = self.follows.get_mut(&id).filter(|held| held.views > 0) else {
			return;
		};
		held.views -= 1;
		if held.views < 2 {
			release_encoding(held.encoded.get_mut(), self.encoded_bytes.get_mut());
		}
		if held.views > 0 {
			return;
		}
		if matches!(held.phase, Phase::Stopped(why) if why.remembered()) {
			self.remembered.push_back(id);
			if self.remembered.len() > MAX_REMEMBERED {
				let oldest = self.remembered.pop_front();
				self.forget(oldest, out);
			}
		} else {
			self.forget(Some(id), out);
		}
	}
	/// Let everything go: the session is closing.
	pub fn close(&mut self, out: &mut Effects<H>) {
		self.remembered.clear();
		let ids: Vec<FollowId> = self.follows.keys().copied().collect();
		for id in ids {
			self.forget(Some(id), out);
		}
	}
	/// One object as a view reads it now.
	pub fn view(&self, id: FollowId) -> Result<View, Refusal> {
		let held = self.follows.get(&id).ok_or(Refusal::Follow)?;
		let copy = held.reading.copy();
		Ok(View {
			current: held.stamp(),
			children: held.children(),
			stopped: match held.phase {
				Phase::Following { .. } => None,
				Phase::Stopped(why) => Some(why),
			},
			copy: copy
				.revision()
				.filter(|_| held.confirmed() || !copy.current())
				.and_then(|revision| self.encode_view(held).map(|state| Snapshot { revision, state })),
		})
	}

	/// Each response owns its bytes. With several views, encode one state
	/// and lend its cached bytes to the response copies. One view keeps the
	/// original path, handing its freshly encoded bytes to the response.
	fn encode_view(&self, held: &Follow<H>) -> Option<Vec<u8>> {
		if held.views < 2 {
			return held.reading.copy().state();
		}
		if let Some(encoded) = held.encoded.borrow().as_ref() {
			return Some(encoded.clone());
		}
		let fresh = held.reading.copy().state()?;
		let used = self.encoded_bytes.get();
		let bytes = fresh.capacity();
		if bytes > MAX_ENCODED_BYTES - used {
			return Some(fresh);
		}
		let response = fresh.clone();
		held.encoded.replace(Some(fresh));
		self.encoded_bytes.set(used + bytes);
		Some(response)
	}

	/// Stop a follow that has not stopped, and wake its views. The session
	/// lets go what it held for it, and tells a host that `follows` on.
	/// False when the follow had stopped or gone already.
	fn stop(&mut self, id: FollowId, why: Stopped, follows: bool, out: &mut Effects<H>) -> bool {
		let Some(held) = self.follows.get_mut(&id) else {
			return false;
		};
		if matches!(held.phase, Phase::Stopped(_)) {
			return false;
		}
		held.replacement = None;
		if why.keeps_copy() && (held.confirmed() || !held.reading.copy().current()) {
			held.reading.stop();
		} else {
			held.reading.retire();
			release_encoding(held.encoded.get_mut(), self.encoded_bytes.get_mut());
		}
		let left = core::mem::replace(&mut held.phase, Phase::Stopped(why));
		out.left.extend(Left::of(left, follows));
		out.woke.push(held.wake.clone());
		true
	}
	/// Drop a follow, and let go what the session still held for it.
	fn forget(&mut self, id: Option<FollowId>, out: &mut Effects<H>) {
		let Some(mut held) = id.and_then(|id| self.follows.remove(&id)) else {
			return;
		};
		release_encoding(held.encoded.get_mut(), self.encoded_bytes.get_mut());
		self.by.remove(&held.key);
		out.left.extend(Left::of(held.phase, true));
	}
}
fn release_encoding(encoded: &mut Option<Vec<u8>>, used: &mut usize) {
	if let Some(encoded) = encoded.take() {
		*used -= encoded.capacity();
	}
}

impl<H: Handles> Left<H> {
	/// What a phase held, when it held anything. The host is told only
	/// where the session reached one that `follows` on.
	fn of(phase: Phase<H>, follows: bool) -> Option<Self> {
		match phase {
			Phase::Following { asking, reached, .. } => Some(Self {
				asking,
				unfollow: follows && reached.is_some(),
				reached,
			}),
			Phase::Stopped(_) => None,
		}
	}
}
