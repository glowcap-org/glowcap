//! One session-owned event journal for local and attached consumers. Retained
//! callback origins reauthorize queued data. Tokens never reconstruct authority.
mod archive;
mod membership;
mod origin;
mod outgoing;
mod projection;
pub(super) mod reader;
#[cfg(test)]
mod tests;
use super::{InboxOrigin, ReceivedLine};
use crate::wall_clock::WallClock;
use glowcap::{Ref, Result, loam};
pub use origin::Origin;
use rooms_application::{content::session::custody, room::attachment::Attachment};
use rooms_glowcap::client::{Deadline, Tasks};
use std::{
	cell::{Cell, RefCell},
	collections::{BTreeMap, VecDeque},
	rc::{Rc, Weak},
};
use tokio::sync::Notify;

/// The refusal for a cursor or token from an earlier run of this journal. The
/// page reads it as `activity-cursor-stale` and opens the session again.
fn stale_cursor(detail: &str) -> glowcap::Error {
	loam::refusal(rooms_application::failure::FailureCode::ActivityCursorStale.line(detail))
}

/// The most events activity keeps. A reader further behind meets a gap.
pub const MAX_EVENTS: usize = 4096;
const MAX_BYTES: usize = 16 * 1024 * 1024;
const MAX_READS: usize = 16;
/// The longest activity token the session reads back: the run's marker in
/// hexadecimal, a colon, and a decimal position.
pub const MAX_TOKEN_BYTES: usize = 103;

pub struct Event<P: Tasks> {
	pub data: String,
	history: RefCell<History>,
	pub origin: Origin,
	pub files: Vec<Attachment<Ref>>,
	pub incoming: Option<Incoming>,
	pub line: Option<Rc<ReceivedLine<P>>>,
	charge: Option<Charge>,
}
/// A journal event and when the journal reserved room for it, in Unix
/// milliseconds. A reader that arrives later presents the event at the time
/// it happened. An outgoing line reserves before it is sent and takes its
/// place in the journal when the send settles, so its time is from before
/// the send and can precede the time of an entry before it.
pub struct Accepted<P: Tasks> {
	pub at: u64,
	pub event: Rc<Event<P>>,
}
pub enum Incoming {
	Hand(custody::Role, Ref),
	Offer(custody::Role, String, RefCell<Option<Ref>>),
}
impl Incoming {
	pub fn role(&self) -> custody::Role {
		match self {
			Self::Hand(role, _) | Self::Offer(role, _, _) => *role,
		}
	}
	pub(super) fn offer(role: custody::Role, uri: &str) -> core::result::Result<Self, String> {
		if uri.len() > loam::ReferenceRequest::MAX_URI_BYTES {
			return Err("Offered capability recipe exceeds its bound".into());
		}
		glowcap::parse_sturdyref(uri, glowcap::CaptpVersion::V1_0).map_err(|error| error.to_string())?;
		Ok(Self::Offer(role, uri.into(), RefCell::new(None)))
	}
}
enum History {
	None,
	Reserved,
	Recorded(rooms_application::archive::Coordinates),
}
impl History {
	/// A direct edit reserves archive identity backing before the line changes.
	/// Three bounded UTF-16 identities may require three UTF-8 bytes per unit.
	/// Recording fills that reservation synchronously at commit. File actors can
	/// already share the immutable event without forcing a second event copy.
	fn bytes(&self) -> usize {
		match self {
			Self::None => 0,
			Self::Reserved => 9 * rooms_application::archive::MAX_ID_BYTES,
			Self::Recorded(value) => value.source.heap_bytes() + value.generation.heap_bytes() + value.id.heap_bytes(),
		}
	}
}
pub struct ActivityDelivery<P: Tasks> {
	pub cursor: u64,
	/// Where the journal ended when this delivery was chosen. A reader that
	/// began behind it knows which events were already there.
	pub head: u64,
	pub gap: bool,
	pub unavailable: bool,
	pub event: Option<Accepted<P>>,
}
struct Charge {
	bytes: Rc<Cell<usize>>,
	count: usize,
}
impl Drop for Charge {
	fn drop(&mut self) {
		self.bytes.set(self.bytes.get() - self.count);
	}
}
impl<P: Tasks> Event<P> {
	fn bytes(&self) -> usize {
		size_of::<Self>()
			+ 2 * size_of::<usize>()
			+ self.files.len() * reader::file_bytes::<P>()
			+ self.data.capacity()
			+ match &self.incoming {
				Some(Incoming::Offer(_, uri, _)) => uri.capacity(),
				_ => 0,
			}
			+ self.history.borrow().bytes()
			+ self.files.capacity() * size_of::<Attachment<Ref>>()
			+ self
				.files
				.iter()
				.map(|file| file.description.retained_bytes())
				.sum::<usize>()
	}
}
impl<P: Tasks> Event<P> {
	/// Whether this is the session's membership report, which its pages read
	/// and a reader of conversations passes by its cursor.
	pub fn is_membership_report(&self) -> bool {
		matches!(self.origin, Origin::Session { .. })
	}
	pub fn history(&self) -> Option<rooms_application::archive::Coordinates> {
		match &*self.history.borrow() {
			History::Recorded(value) => Some(value.clone()),
			History::None | History::Reserved => None,
		}
	}
}
struct Entry<P: Tasks> {
	id: u64,
	at: u64,
	event: Rc<Event<P>>,
	files: Vec<Ref>,
}
/// Entries are pushed in the order their ids are assigned and leave only from
/// the front, so ids ascend and a search by id is a bisection.
fn first_after<P: Tasks>(entries: &VecDeque<Entry<P>>, cursor: u64) -> Option<&Entry<P>> {
	entries.get(entries.partition_point(|entry| entry.id <= cursor))
}
fn with_id<P: Tasks>(entries: &VecDeque<Entry<P>>, id: u64) -> Option<&Entry<P>> {
	first_after(entries, id.checked_sub(1)?).filter(|entry| entry.id == id)
}
pub(in crate::session::managed) struct PreparedEvent<P: Tasks> {
	activity: Rc<Activity<P>>,
	pub(in crate::session::managed) event: Rc<Event<P>>,
	files: Vec<Ref>,
	at: u64,
}
impl<P: Tasks> PreparedEvent<P> {
	fn commit(self) {
		let activity = &self.activity;
		let id = activity.next.get();
		#[expect(
			clippy::expect_used,
			reason = "a u64 event counter does not reach its ceiling in a process lifetime, and a wrap would alias event identities"
		)]
		activity
			.next
			.set(id.checked_add(1).expect("synchronously admitted event identity"));
		if let Some(line) = &self.event.line {
			activity.lines.borrow_mut().insert(line.id().get(), line.clone());
		}
		if self
			.event
			.incoming
			.as_ref()
			.is_some_and(|item| item.role() == custody::Role::RoomAccess)
			&& let Some(offers) = activity.room_offers.get()
		{
			let _ = offers.send((id, self.event.clone()));
		}
		let mut entries = activity.entries.borrow_mut();
		if entries.len() == MAX_EVENTS
			&& let Some(oldest) = entries.pop_front()
		{
			activity.evicted.set(oldest.id);
		}
		entries.push_back(Entry {
			id,
			at: self.at,
			event: self.event,
			files: self.files,
		});
		activity.changed.notify_waiters();
	}
}
/// Backlog and direct-line lifetime have separate budgets. Display eviction
/// cannot retire an editable direct line. Withdrawal and session close do.
pub struct Activity<P: Tasks> {
	room_offers: std::cell::OnceCell<tokio::sync::broadcast::Sender<(u64, Rc<Event<P>>)>>,
	host: glowcap::Host,
	platform: P,
	/// Wall time for an accepted event, read from this journal's platform.
	clock: fn(&P) -> core::result::Result<u64, crate::wall_clock::Error>,
	entries: RefCell<VecDeque<Entry<P>>>,
	/// The newest membership report, outside the backlog
	/// (`membership::report_membership`).
	report: RefCell<Option<Entry<P>>>,
	bytes: Rc<Cell<usize>>,
	next: Cell<u64>,
	/// The newest id an event held before it left the front. A reader behind
	/// it missed an event, so only it marks a gap. Membership reports take ids
	/// too, and a replaced one leaves an id no reader missed.
	evicted: Cell<u64>,
	incarnation: Cell<Option<loam::LiveIncarnation>>,
	lines: RefCell<BTreeMap<u64, Rc<ReceivedLine<P>>>>,
	closed: Cell<bool>,
	changed: Rc<Notify>,
	reads: Rc<super::deferred::Waits<P>>,
	reader: RefCell<Option<Ref>>,
	failure: RefCell<Option<glowcap::Error>>,
}
impl<P: Tasks> Activity<P> {
	pub(super) fn new(host: glowcap::Host, platform: P) -> Self
	where
		P: WallClock,
	{
		Self {
			host,
			platform,
			clock: P::unix_millis,
			entries: Default::default(),
			report: Default::default(),
			bytes: Rc::new(Cell::new(0)),
			next: Cell::new(1),
			evicted: Cell::new(0),
			incarnation: Cell::new(None),
			room_offers: Default::default(),
			lines: Default::default(),
			closed: Cell::new(false),
			changed: Rc::new(Notify::new()),
			reads: super::deferred::Waits::new(MAX_READS),
			reader: Default::default(),
			failure: Default::default(),
		}
	}
}
impl<P: Tasks + Deadline + Clone + 'static> Activity<P> {
	fn reserve(self: &Rc<Self>, mut event: Event<P>, evict: bool) -> core::result::Result<PreparedEvent<P>, String> {
		if self.closed.get() {
			return Err("Session activity has closed".into());
		}
		let at = (self.clock)(&self.platform).map_err(|error| error.to_string())?;
		let bytes = event.bytes();
		if bytes > MAX_BYTES {
			return Err("Session event exceeds its byte budget".into());
		}
		self.next
			.get()
			.checked_add(1)
			.ok_or("Session activity tokens exhausted")?;
		if event.line.is_some() && self.lines.borrow().len() == MAX_EVENTS {
			return Err("Direct line custody is full".into());
		}
		let mut entries = self.entries.borrow_mut();
		while bytes > MAX_BYTES - self.bytes.get() {
			if !evict {
				return Err("Session event reservation exceeds retained byte budget".into());
			}
			let Some(oldest) = entries.pop_front() else {
				return Err("Session event custody is full; release held files and events".into());
			};
			self.evicted.set(oldest.id);
			drop(oldest);
		}
		self.bytes.set(self.bytes.get() + bytes);
		event.charge = Some(Charge {
			bytes: self.bytes.clone(),
			count: bytes,
		});
		let event = Rc::new(event);
		Ok(PreparedEvent {
			activity: self.clone(),
			event,
			files: Vec::new(),
			at,
		})
	}
	fn prepare(self: &Rc<Self>, event: Event<P>, evict: bool) -> core::result::Result<PreparedEvent<P>, String> {
		let mut prepared = self.reserve(event, evict)?;
		prepared.prepare_files().map_err(|error| error.to_string())?;
		Ok(prepared)
	}
	fn push(self: &Rc<Self>, event: Event<P>) -> core::result::Result<(), String> {
		self.prepare(event, true)?.commit();
		Ok(())
	}
	/// The confirmed Loam lifetime fences presentation identities across reopen.
	/// Binding is one-time even when no events have yet been accepted.
	pub fn bind_incarnation(&self, marker: loam::LiveIncarnation) -> Result<()> {
		if self.incarnation.get().is_some() {
			return Err(loam::refusal("activity incarnation already bound"));
		}
		self.incarnation.set(Some(marker));
		Ok(())
	}
	/// The confirmed lifetime in lowercase hexadecimal: every token's prefix.
	pub fn incarnation_hex(&self) -> Result<String> {
		use std::fmt::Write;
		let marker = self
			.incarnation
			.get()
			.ok_or_else(|| loam::refusal("activity lifetime is not confirmed"))?;
		let mut hex = String::with_capacity(82);
		for byte in marker.encode() {
			let _ = write!(&mut hex, "{byte:02x}");
		}
		Ok(hex)
	}
	/// A bounded local subscription to new room offers, independent of the
	/// terminal journal. The original callback and source are checked at acceptance.
	pub fn room_offers(&self) -> tokio::sync::broadcast::Receiver<(u64, Rc<Event<P>>)> {
		self.room_offers
			.get_or_init(|| tokio::sync::broadcast::channel(32).0)
			.subscribe()
	}
	pub fn token(&self, cursor: u64) -> Result<String> {
		let mut token = self.incarnation_hex()?;
		token.reserve(21);
		token.push(':');
		token.push_str(&cursor.to_string());
		Ok(token)
	}
	pub(super) fn parse_token(&self, token: &str) -> Result<u64> {
		if token.len() > MAX_TOKEN_BYTES {
			return Err(loam::refusal("activity token exceeds its bound"));
		}
		let (incarnation, counter) = token
			.split_once(':')
			.ok_or_else(|| loam::refusal("invalid activity token"))?;
		if incarnation != self.incarnation_hex()? {
			return Err(stale_cursor("activity token belongs to another incarnation"));
		}
		let id = counter
			.parse::<u64>()
			.map_err(|_| loam::refusal("invalid activity counter"))?;
		if id.to_string() != counter {
			return Err(loam::refusal("noncanonical activity counter"));
		}
		Ok(id)
	}
	pub fn cursor(&self) -> u64 {
		self.next.get() - 1
	}
	pub(super) fn read_actor(&self) -> Result<Ref> {
		self.reader
			.borrow()
			.as_ref()
			.cloned()
			.ok_or_else(|| loam::refusal("activity reader is not initialized"))
	}
	pub(super) fn file(&self, id: u64, index: usize) -> Result<Ref> {
		with_id(&self.entries.borrow(), id)
			.and_then(|entry| entry.files.get(index))
			.cloned()
			.ok_or_else(|| loam::refusal("activity file token has expired"))
	}
	pub(in crate::session::managed) fn event(&self, id: u64) -> Result<Rc<Event<P>>> {
		with_id(&self.entries.borrow(), id)
			.map(|entry| entry.event.clone())
			.ok_or_else(|| loam::refusal("activity token has expired"))
	}
	fn withdraw(&self, id: u64) {
		if let Some(line) = self.lines.borrow_mut().remove(&id) {
			line.retire();
		}
	}
}
impl<P: Tasks + Deadline + Clone + 'static> PreparedEvent<P> {
	pub(in crate::session::managed) fn prepare_files(&mut self) -> Result<()> {
		if self.files.len() == self.event.files.len() {
			return Ok(());
		}
		let activity = &self.activity;
		self.files = (0..self.event.files.len())
			.map(|index| activity.file_actor(&activity.host, activity.platform.clone(), self.event.clone(), index))
			.collect::<Result<Vec<_>>>()?;
		Ok(())
	}
}
impl<P: Tasks + Deadline + Clone + 'static> super::Session<P> {
	pub fn activity(&self) -> Rc<Activity<P>> {
		self.state.activity.clone()
	}
	/// The single production supervisor feeds this parser, independently of
	/// attached viewers. All adapters receive the same domain event projection.
	pub fn activity_receiver(&self, target: &super::MembershipTarget) -> super::MembershipReceiver {
		projection::receiver(
			target.clone(),
			Rc::downgrade(&self.state),
			Rc::downgrade(&self.state.activity),
			Rc::new(self.line_receiver()),
		)
	}
	pub fn activity_receivers(&self) -> impl FnMut(&super::MembershipTarget) -> super::MembershipReceiver + 'static {
		let events = Rc::downgrade(&self.state.activity);
		let owner = Rc::downgrade(&self.state);
		let lines = Rc::new(self.line_receiver());
		move |target| projection::receiver(target.clone(), owner.clone(), events.clone(), lines.clone())
	}
}
impl<P: Tasks + Deadline + Clone + 'static> Activity<P> {
	/// Trusted in-process consumers still recheck the original callback before
	/// delivery. Remote viewers additionally enter through a managed read facade.
	pub async fn receive_after(
		self: &Rc<Self>,
		host: &glowcap::Host,
		platform: P,
		cursor: u64,
		wait: bool,
	) -> Result<ActivityDelivery<P>> {
		reader::receive(&Rc::downgrade(self), host, platform, cursor, wait).await
	}
	pub(super) async fn close(&self, platform: &P) -> Result<()> {
		self.closed.set(true);
		self.changed.notify_waiters();
		if !self.reads.is_empty()
			&& platform
				.within(
					rooms_application::room::authority::REQUEST_TIMEOUT_MS,
					self.reads.drained(),
				)
				.await
				.is_none()
		{
			return Err(loam::refusal("activity reads still own unresolved waits; retry close"));
		}
		self.reader.borrow_mut().take();
		self.entries.borrow_mut().clear();
		self.report.borrow_mut().take();
		for line in self.lines.borrow_mut().values() {
			line.retire();
		}
		self.lines.borrow_mut().clear();
		match self.failure.borrow_mut().take() {
			Some(error) => Err(error),
			None => Ok(()),
		}
	}
}
