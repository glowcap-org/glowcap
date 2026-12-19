//! Bound standing views independently of the shared provider or the number
//! of conversations. Keep history through the host's normal closed retention.
//! Unconfirmed transcript admissions share the host's capacity.
use super::{Env, Handle, Rooms, Shared, Shown};
use crate::bot::engine::shown_threads::{Change, HOSTING_DEADLINE, One, Status, Thread, withdraw_direct, within};
use crate::bot::ledger::MAX_OPEN;
use crate::bot::rooms::{Hosted, OpenLiveError, RoomsError, RoomsErrorKind, Share, Transcript, TranscriptHostError};
use rooms_application::live::hosting;
use tokio::time::Instant;

/// Leave room in the hosting table for transcripts, operator views and other
/// hosted work alongside this bot's standing views.
pub(super) const MAX_STANDING: usize = hosting::MAX_OPEN / 2;

pub(super) enum Space {
	Free,
	Replace(usize),
	Busy,
}

impl Space {
	pub(super) fn can_open(&self) -> bool {
		!matches!(self, Self::Busy)
	}

	pub(super) fn evict(self, held: &mut Vec<One>) -> Option<Box<One>> {
		let Self::Replace(at) = self else { return None };
		let one = held.remove(at);
		one.reporting.stop();
		Some(Box::new(one))
	}
}

pub(super) fn space<R: Rooms>(env: &Env<'_, R>, held: &[One], shared: &Shared, retiring: usize) -> Space {
	// Count an open reservation only until its object joins the held views.
	let opening = shared
		.active
		.keys()
		.filter(|stem| !held.iter().any(|one| &one.stem == *stem))
		.count();
	if held.len() + opening + retiring + shared.unconfirmed.len() < MAX_STANDING {
		return Space::Free;
	}
	let ledger = env.ledger.borrow();
	let turns = ledger.open();
	let threads = env.threads.borrow();
	let now = Instant::now();
	held.iter()
		.enumerate()
		.filter(|(_, one)| {
			let pending = &one.turn_links;
			!pending.sending
				&& one.retry_after.is_none_or(|after| now >= after)
				&& !threads.is_opening(if env.config.shared_session() {
					crate::bot::harness_sessions::SHARED_STEM
				} else {
					&one.stem
				})
				&& !pending.reseat
				&& pending.waiting.is_empty()
				&& !shared.busy(&one.stem)
				&& !turns.iter().any(|id| {
					ledger.phase(*id).and_then(|phase| phase.conversation()) == Some(&one.origin.conversation)
				})
		})
		.min_by_key(|(_, one)| !one.watch.is_offer())
		.map_or(Space::Busy, |(at, _)| Space::Replace(at))
}

/// How to settle the exact host object once its standing view is removed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(in crate::bot::engine::shown_threads) enum Disposition {
	Archive(Status),
	CloseAndWithdraw,
	Withdraw,
}

impl Disposition {
	pub(super) async fn apply<R: Rooms>(self, env: &Env<'_, R>, handle: Handle) -> Result<(), RoomsError> {
		let ending = match self {
			Self::Archive(status) => Some(status),
			Self::CloseAndWithdraw => Some(Status::Closed),
			Self::Withdraw => None,
		};
		if let Some(status) = ending {
			let closed = Change::End(status);
			let result = within(HOSTING_DEADLINE, env.rooms.change::<Thread>(handle, &closed)).await;
			if result.as_ref().is_err_and(|error| error.live_object_gone()) {
				return Ok(());
			}
			if matches!(self, Self::Archive(_)) {
				return result;
			}
		}
		match within(HOSTING_DEADLINE, env.rooms.withdraw(handle)).await {
			Err(error) if error.live_object_gone() => Ok(()),
			result => result,
		}
	}
}

pub(in crate::bot::engine::shown_threads) async fn retire<R: Rooms>(
	env: &Env<'_, R>,
	handle: Handle,
	disposition: Disposition,
	original: Option<&One>,
) -> bool {
	if let Some(one) = original {
		// A publisher still queued here never issued a host call.
		env.shown_threads
			.started
			.borrow_mut()
			.retain(|following| following.handle != handle);
		one.reporting.settled().await;
	}
	if env.shown_threads.shared.borrow().host_has_ended(handle) {
		return true;
	}
	if let Some(one) = original {
		withdraw_direct(env, one).await;
	}
	if let Err(error) = disposition.apply(env, handle).await {
		env.store
			.log(&format!("could not settle a standing agent view: {}", error.message));
		if env.config.shared_session() {
			env.shown_threads
				.shared
				.borrow_mut()
				.unconfirmed
				.hold(handle, disposition, env.rooms.publication_probe());
		}
		return false;
	}
	true
}

/// Account for a transcript open or share that may have committed after
/// preparation stopped waiting. The publisher settles known objects on the
/// attachment that admitted them. An unknown handle holds capacity until
/// that attachment is gone.
pub(in crate::bot::engine) async fn host_transcript<R: Rooms>(
	env: &Env<'_, R>,
	state: &Transcript,
	share: &Share,
	until: Instant,
) -> Result<Hosted, RoomsError> {
	let shown = &env.shown_threads;
	// The ledger also bounds the number of preparations already in flight.
	if shown.shared.borrow().unconfirmed.len() >= MAX_OPEN {
		return Err(RoomsError::new(
			RoomsErrorKind::Unreachable,
			"the session still has too many unconfirmed live operations",
		));
	}
	match env.rooms.host_transcript(state, share, until).await {
		Ok(hosted) => Ok(hosted),
		Err(TranscriptHostError::Open(error)) => Err(shown
			.shared
			.borrow_mut()
			.unconfirmed
			.open_error(error, || env.rooms.publication_probe())),
		Err(TranscriptHostError::Unlinked { handle, error }) => {
			withdraw_unlinked(shown, handle);
			Err(error)
		}
	}
}

pub(in crate::bot::engine) fn withdraw_unlinked(shown: &Shown, handle: Handle) {
	shown.shared.borrow_mut().unconfirmed.queue_unlinked(handle);
	shown.news.notify_one();
}

/// A shared open that may have allocated an object still owns its slot.
pub(in crate::bot::engine::shown_threads) async fn open_standing<R: Rooms>(
	env: &Env<'_, R>,
	thread: &Thread,
) -> Result<Handle, RoomsError> {
	if !env.config.shared_session() {
		return within(HOSTING_DEADLINE, env.rooms.open(thread, None)).await;
	}
	env.rooms
		.open_standing_thread(thread, HOSTING_DEADLINE)
		.await
		.map_err(|error| {
			env.shown_threads
				.shared
				.borrow_mut()
				.unconfirmed
				.open_error(error, || env.rooms.publication_probe())
		})
}

/// Unacknowledged work still occupies standing capacity. A later workspace
/// inspection permits retrying cleanup of a known handle. An open with no
/// reply can only settle when a newer attachment proves its host has ended.
#[derive(Default)]
pub(super) struct Unconfirmed {
	probe: u64,
	connection: u64,
	pending: Vec<Unresolved>,
	opening: Vec<u64>,
}

struct Unresolved {
	handle: Handle,
	disposition: Disposition,
	when: RetirementAt,
}

enum RetirementAt {
	Ready,
	AfterInspection(u64),
	InFlight,
}

impl Unconfirmed {
	fn len(&self) -> usize {
		self.pending.len() + self.opening.len()
	}

	pub(super) fn host_has_ended(&self, handle: Handle) -> bool {
		handle.connection < self.connection
	}

	fn open_error(&mut self, error: OpenLiveError, probe: impl FnOnce() -> u64) -> RoomsError {
		match error {
			OpenLiveError::Failed(error) => error,
			OpenLiveError::Unconfirmed { connection, error } => {
				if connection >= self.connection {
					// One-shot providers may have no standing view to arm
					// inspection. The next attachment can retire this slot.
					probe();
					self.opening.push(connection);
				}
				error
			}
		}
	}

	pub(super) fn hold(&mut self, handle: Handle, disposition: Disposition, after: u64) {
		self.retain_retirement(handle, disposition, RetirementAt::AfterInspection(after));
	}

	fn queue_unlinked(&mut self, handle: Handle) {
		self.retain_retirement(handle, Disposition::Withdraw, RetirementAt::Ready);
	}

	fn retain_retirement(&mut self, handle: Handle, disposition: Disposition, when: RetirementAt) {
		if self.host_has_ended(handle) {
			return;
		}
		self.pending.push(Unresolved {
			handle,
			disposition,
			when,
		});
	}

	pub(super) fn inspect(&mut self, probe: u64, connection: u64) -> bool {
		let reattached = connection > self.connection;
		self.probe = probe;
		self.connection = connection;
		self.pending
			.retain(|retirement| retirement.handle.connection >= connection);
		self.opening.retain(|opening| *opening >= connection);
		reattached
	}

	pub(super) fn ready(&mut self) -> Option<(Handle, Disposition)> {
		let retirement = self.pending.iter_mut().find(|retirement| match retirement.when {
			RetirementAt::Ready => true,
			RetirementAt::AfterInspection(after) => after < self.probe,
			RetirementAt::InFlight => false,
		})?;
		retirement.when = RetirementAt::InFlight;
		Some((retirement.handle, retirement.disposition))
	}

	pub(super) fn settled(&mut self, handle: Handle, retry_after: Option<u64>) {
		if let Some(at) = self.pending.iter().position(|retirement| retirement.handle == handle) {
			if let Some(after) = retry_after {
				self.pending[at].when = RetirementAt::AfterInspection(after);
			} else {
				self.pending.swap_remove(at);
			}
		}
	}
}

#[cfg(test)]
#[test]
fn an_unconfirmed_archive_occupies_its_slot_until_confirmation_or_reattachment() {
	let handle = |connection| Handle {
		connection,
		object: hosting::ObjectId(1),
	};
	let mut unconfirmed = Unconfirmed::default();
	let archived = Disposition::Archive(Status::Closed);
	unconfirmed.hold(handle(1), archived, 3);
	unconfirmed.inspect(3, 1);
	assert_eq!(unconfirmed.ready(), None);
	unconfirmed.inspect(4, 1);
	assert_eq!(unconfirmed.ready(), Some((handle(1), archived)));
	assert_eq!(unconfirmed.pending.len(), 1);
	assert_eq!(unconfirmed.ready(), None);

	unconfirmed.settled(handle(1), Some(4));
	assert_eq!(unconfirmed.ready(), None);
	unconfirmed.inspect(5, 1);
	assert_eq!(unconfirmed.ready(), Some((handle(1), archived)));
	unconfirmed.settled(handle(1), None);
	assert!(unconfirmed.pending.is_empty());

	unconfirmed.hold(handle(1), Disposition::CloseAndWithdraw, 5);
	unconfirmed.inspect(6, 1);
	assert_eq!(unconfirmed.ready(), Some((handle(1), Disposition::CloseAndWithdraw)));
	unconfirmed.inspect(7, 2);
	unconfirmed.hold(handle(2), Disposition::Withdraw, 7);
	unconfirmed.settled(handle(1), Some(7));
	unconfirmed.hold(handle(1), Disposition::Withdraw, 7);
	assert_eq!(unconfirmed.pending.len(), 1);
	assert_eq!(unconfirmed.pending[0].handle, handle(2));
	unconfirmed.inspect(8, 2);
	assert_eq!(unconfirmed.ready(), Some((handle(2), Disposition::Withdraw)));
}

#[cfg(test)]
#[test]
fn an_unlinked_transcript_can_withdraw_before_another_workspace_inspection() {
	let mut unconfirmed = Unconfirmed::default();
	let handle = Handle {
		connection: 1,
		object: hosting::ObjectId(1),
	};
	unconfirmed.inspect(1, 1);
	unconfirmed.queue_unlinked(handle);
	assert_eq!(unconfirmed.ready(), Some((handle, Disposition::Withdraw)));
	assert_eq!(unconfirmed.ready(), None, "only one withdrawal can be in flight");
	unconfirmed.settled(handle, Some(1));
	assert_eq!(
		unconfirmed.ready(),
		None,
		"an unconfirmed withdrawal waits for inspection"
	);
	unconfirmed.inspect(2, 2);
	assert_eq!(unconfirmed.len(), 0, "the old attachment no longer holds the object");
}

#[cfg(all(test, feature = "test-support"))]
#[test]
fn unconfirmed_withdrawals_leave_no_space_for_a_replacement() {
	let parts = crate::bot::engine::fixture::parts("bot-unconfirmed-archive-budget");
	let env = parts.env();
	let mut shared = Shared::default();
	for id in 1..=MAX_STANDING {
		shared.unconfirmed.hold(
			Handle {
				connection: 1,
				object: hosting::ObjectId(id as u64),
			},
			Disposition::CloseAndWithdraw,
			1,
		);
	}
	assert!(matches!(space(&env, &[], &shared, 0), Space::Busy));
	shared.unconfirmed.inspect(2, 1);
	let (retry, disposition) = shared.unconfirmed.ready().unwrap();
	assert_eq!(disposition, Disposition::CloseAndWithdraw);
	assert!(matches!(space(&env, &[], &shared, 0), Space::Busy));
	shared.unconfirmed.settled(retry, None);
	assert!(matches!(space(&env, &[], &shared, 0), Space::Free));
}

#[cfg(all(test, feature = "test-support"))]
#[test]
fn an_open_without_a_reply_holds_capacity_until_the_attachment_changes() {
	let parts = crate::bot::engine::fixture::parts("bot-unconfirmed-open");
	let env = parts.env();
	let mut shared = Shared::default();
	let probing = std::cell::Cell::new(false);
	let failed_open = || OpenLiveError::Unconfirmed {
		connection: 1,
		error: RoomsError::new(RoomsErrorKind::Uncertain, "no reply"),
	};
	for _ in 0..MAX_STANDING {
		shared.unconfirmed.open_error(failed_open(), || {
			probing.set(true);
			0
		});
	}
	assert!(probing.get());
	assert!(matches!(space(&env, &[], &shared, 0), Space::Busy));
	shared.unconfirmed.inspect(2, 1);
	assert!(matches!(space(&env, &[], &shared, 0), Space::Busy));
	assert_eq!(shared.unconfirmed.ready(), None);
	shared.unconfirmed.inspect(3, 2);
	shared
		.unconfirmed
		.open_error(failed_open(), || panic!("the previous attachment is gone"));
	assert_eq!(shared.unconfirmed.len(), 0);
	assert!(matches!(space(&env, &[], &shared, 0), Space::Free));
}
