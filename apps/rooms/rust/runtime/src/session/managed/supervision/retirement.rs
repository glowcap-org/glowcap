//! Private lifetime custody can only retire the exact returned name or seat.
use crate::session::managed::Retired;
use glowcap::{Argument, Host, Ref, Result, loam};
use rooms_application::{content::session::custody, room::join_token};
use std::{
	cell::{Cell, RefCell},
	future::Future,
	pin::Pin,
};
use tokio::sync::{Mutex, Notify};

#[cfg(test)]
mod tests;

enum Outcome {
	Unstarted,
	Pending,
	/// The admission confirmed no endpoint: it was refused, never sent, or its
	/// outcome is unknown. A join that landed unseen is this connection's seat,
	/// and the room settles the row's next join from this connection to that
	/// same seat. So retiring it for a changed row is local. Retiring it for a
	/// removed row leaves through the room's entrance, when this owner holds
	/// it.
	Unconfirmed,
	Ready(Ref),
	Closed,
}
type Observation = Pin<Box<dyn Future<Output = Result<Argument>>>>;

/// Where an owner's membership is in its life.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Phase {
	/// Serving its row.
	Serving,
	/// Closing, as the session closes or its seat moves to another owner.
	Closing,
	/// The session's leaving set holds it, so a failed leave tries again on
	/// its own. A removed row's leave also gives up a seat its unconfirmed
	/// join may hold, through the room's entrance.
	Leaving(Retired),
	/// The leave is given up: its place came back, or the person dismissed
	/// its final refusal. Nothing more is sent and no failure is reported.
	Withdrawn,
}

/// One fixed Rc owner per supervised membership retains one exact raw
/// endpoint returned by its admitted effect. It is private, exposes no call or
/// reference accessor, and sends only `leave`. Public results
/// continue to use source-dependent facets. A boxed vow observation exists only
/// during retirement and survives interrupted waits. Terminal refusal keeps the
/// same target for idempotent retry. The membership registry bounds these owners
/// independently of transient executor jobs, so live seats do not fill receipts.
/// Direct workers retain no raw route here. They observe the exporter behind
/// their exact admitted access field, including a committed Loam dependent
/// facet. One borrowed Session shell shares the Host's existing connection.
/// Dropping it never closes the channel. Keeping the observer independent of
/// effect outcomes prevents a readiness acknowledgment from erasing lifetime
/// custody. The existing registry accounts for siblings before explicit close.
/// A changed row's next worker never waits behind a leave for an outcome
/// that stays unknown. A removed row has no next worker, so it gives up a
/// seat its join may have landed through the room's entrance.
pub(in crate::session::managed) struct Owner {
	host: Host,
	pub(super) profile: Option<(super::profile::Seat, crate::session::managed::InboxOrigin)>,
	pub(super) room_ended: Cell<bool>,
	pub(super) room: Option<(
		custody::FieldKey<custody::RoomInbox>,
		custody::FieldKey<custody::RoomSeat>,
	)>,
	pub(super) direct_inbox: Option<custody::FieldKey<custody::DirectInbox>>,
	pub(super) direct_thread: RefCell<super::direct_thread::Publication>,
	pub(super) exact_registration: Option<custody::FieldKey<custody::DirectoryInbox>>,
	outcome: RefCell<Outcome>,
	/// The room join's dispatch custody and the leave that ends its seat,
	/// held from a sent join until its outcome confirms a seat or refusal, or
	/// until a removed row's leave through the entrance settles.
	entrance: RefCell<Option<Entrance>>,
	/// The connection a sent room join went through, when the host can name
	/// it. A seat that join took ends with it.
	entered: RefCell<Option<glowcap::Session>>,
	phase: Cell<Phase>,
	observation: Mutex<Option<Observation>>,
	changed: Notify,
	lifetime: RefCell<Option<glowcap::Session>>,
}
impl Owner {
	pub(super) fn new(host: Host) -> Self {
		Self {
			host,
			exact_registration: None,
			direct_inbox: None,
			direct_thread: RefCell::default(),
			profile: None,
			room: None,
			room_ended: Cell::new(false),
			outcome: RefCell::new(Outcome::Unstarted),
			entrance: RefCell::new(None),
			entered: RefCell::new(None),
			phase: Cell::new(Phase::Serving),
			observation: Mutex::new(None),
			changed: Notify::new(),
			lifetime: RefCell::new(None),
		}
	}
	/// An admission starts.
	pub(in crate::session::managed) fn begin(&self) {
		*self.outcome.borrow_mut() = Outcome::Pending;
		self.changed.notify_waiters();
	}
	/// A room join was sent as `verb` with `args` through `entrance`, whose
	/// target 0 is the object that took it: the room's entrance, or the
	/// directory that lists the room. Its leave goes to that same object and
	/// carries the join's own token, and the publication when a directory
	/// took the join (`join_token::leave_of_join`). Other admissions keep
	/// none, since only a room seat is left this way.
	pub(in crate::session::managed) fn sent(
		&self,
		entrance: loam::Continuation,
		reply_bytes: usize,
		verb: &str,
		args: &[Argument],
	) {
		let leave = join_token::leave_of_join(verb).and_then(|(leave, carried)| {
			let carried = carried
				.iter()
				.map(|at| args.get(*at).cloned())
				.collect::<Option<Vec<_>>>()?;
			Some((leave, carried))
		});
		if self.room.is_some()
			&& let Some((leave, carried)) = leave
		{
			// tolerant: an entrance whose connection cannot be read keeps its
			// leave, which then waits for the room's answer to count it done.
			*self.entered.borrow_mut() = entrance
				.project(0)
				.ok()
				.and_then(|target| exporter(&self.host, &target).ok().flatten());
			*self.entrance.borrow_mut() = Some(Entrance {
				continuation: entrance,
				reply_bytes,
				leave,
				carried,
			});
		}
	}
	pub(in crate::session::managed) fn ready(&self, target: Ref) -> Result<()> {
		*self.lifetime.borrow_mut() = exporter(&self.host, &target)?;
		self.entrance.take();
		*self.outcome.borrow_mut() = Outcome::Ready(target);
		self.changed.notify_waiters();
		Ok(())
	}
	/// The admission ended without an endpoint this owner holds.
	pub(in crate::session::managed) fn unconfirmed(&self) {
		*self.outcome.borrow_mut() = Outcome::Unconfirmed;
		self.changed.notify_waiters();
	}
	/// The room refused the admission or never received it, so it seated
	/// nothing and there is no seat to leave.
	pub(in crate::session::managed) fn refused(&self) {
		self.entrance.take();
		self.unconfirmed();
	}
	/// The session's leaving set took this membership, so a failed leave is
	/// tried again with backoff rather than on the next pass. A removed
	/// row's leave also gives up a seat an unconfirmed join may hold.
	pub(in crate::session::managed) fn retire(&self, retired: Retired) {
		if self.phase.get() != Phase::Withdrawn {
			self.phase.set(Phase::Leaving(retired));
		}
	}
	/// Whether a failed leave tries again on its own. One the room refused
	/// for good waits for the person to dismiss it.
	pub(in crate::session::managed) fn leaves_alone(&self) -> bool {
		matches!(self.phase.get(), Phase::Leaving(_)) && !matches!(*self.outcome.borrow(), Outcome::Closed)
	}
	fn departing(&self) -> bool {
		self.phase.get() == Phase::Leaving(Retired::Removed)
	}
	/// Give up the leave, as its place came back or the person dismissed it.
	/// A leave names its own seat or join, so one sent after the place came
	/// back ends nothing. Withdrawing keeps it from trying again and from
	/// reporting a failure for a place the person holds again.
	pub(in crate::session::managed) fn withdraw(&self) {
		self.phase.set(Phase::Withdrawn);
		self.changed.notify_waiters();
	}
	/// Give up the leave: nothing more is sent, and the outcome is closed.
	fn abandon(&self) {
		self.entrance.take();
		*self.outcome.borrow_mut() = Outcome::Closed;
		self.changed.notify_waiters();
	}
	/// The job that owned this admission was retired before it reported an
	/// outcome, so no endpoint is confirmed. An outcome the job already
	/// reported stays.
	pub(in crate::session::managed) fn forfeit(&self) {
		let mut outcome = self.outcome.borrow_mut();
		if matches!(*outcome, Outcome::Pending) {
			*outcome = Outcome::Unconfirmed;
			drop(outcome);
			self.changed.notify_waiters();
		}
	}
	pub(in crate::session::managed) fn closing(&self) -> bool {
		self.phase.get() != Phase::Serving
	}
	pub(super) fn connection_lost(&self) -> bool {
		self.lifetime
			.borrow()
			.as_ref()
			.is_some_and(|session| !session.is_open())
	}
	/// Whether the connection a seat of this owner's is on has ended: the one
	/// its confirmed seat came over, or the one its unconfirmed join went
	/// through. The room ends a connection's seats with the connection, so
	/// no seat is left to leave.
	pub(super) fn seat_connection_ended(&self) -> bool {
		self.connection_lost() || self.entered.borrow().as_ref().is_some_and(|session| !session.is_open())
	}
	pub(super) fn connection(&self) -> Option<glowcap::Session> {
		self.lifetime.borrow().as_ref().map(glowcap::Session::borrowed)
	}
	pub(super) fn begin_close(&self) {
		if self.phase.get() == Phase::Serving {
			self.phase.set(Phase::Closing);
		}
	}
	pub(in crate::session::managed) fn observe(&self, session: Option<glowcap::Session>) -> Result<()> {
		let Some(session) = session else { return Ok(()) };
		let mut lifetime = self.lifetime.borrow_mut();
		if let Some(previous) = lifetime.as_ref() {
			return if previous.same_connection(&session) {
				Ok(())
			} else {
				Err(loam::refusal("direct route exporter changed during active membership"))
			};
		}
		*lifetime = Some(session.borrowed());
		self.changed.notify_waiters();
		Ok(())
	}
	/// Names and seats are connection leases. The server withdraws them when
	/// their exporter connection ends, even if no final notification arrives.
	/// Local targets have no transport lifetime and wait for explicit retirement.
	pub(super) async fn ended(&self) -> Result<()> {
		let session = loop {
			let changed = self.changed.notified();
			tokio::pin!(changed);
			changed.as_mut().enable();
			if let Some(session) = self.connection() {
				break session;
			}
			changed.await;
		};
		let _terminal = session.ended().await;
		// Transport failure is affirmative loss of this connection lease,
		// independently of whether physical close itself succeeds.
		*self.outcome.borrow_mut() = Outcome::Closed;
		self.changed.notify_waiters();
		Ok(())
	}
	pub(in crate::session::managed) async fn close(&self) -> Result<()> {
		self.begin_close();
		if !self.departing() {
			self.entrance.take();
		}
		if self.seat_connection_ended() {
			*self.outcome.borrow_mut() = Outcome::Closed;
		}
		loop {
			let changed = self.changed.notified();
			tokio::pin!(changed);
			changed.as_mut().enable();
			if self.phase.get() == Phase::Withdrawn {
				self.abandon();
				return Ok(());
			}
			let target = match &*self.outcome.borrow() {
				Outcome::Unconfirmed if self.entrance.borrow().is_some() => Some(None),
				Outcome::Unstarted | Outcome::Unconfirmed | Outcome::Closed => return Ok(()),
				Outcome::Pending => None,
				Outcome::Ready(target) => Some(Some(target.clone())),
			};
			let Some(target) = target else {
				changed.await;
				continue;
			};
			let mut observation = self.observation.lock().await;
			if matches!(*self.outcome.borrow(), Outcome::Closed) {
				return Ok(());
			}
			let result = loop {
				let changed = self.changed.notified();
				tokio::pin!(changed);
				changed.as_mut().enable();
				if self.phase.get() == Phase::Withdrawn {
					// A sent leave is abandoned with its answer.
					observation.take();
					self.abandon();
					return Ok(());
				}
				let pending = match observation.as_mut() {
					Some(pending) => pending,
					None => observation.insert(self.leave(target.clone())?),
				};
				tokio::select! {
					biased;
					result = pending => break result,
					_ = changed => {}
				}
			};
			observation.take();
			let result = match result {
				// A leave is done once the seat is gone. The room answers a
				// connection that holds no seat this way: the unconfirmed join
				// never landed, a moderator asked the member out, or the room
				// ended. A seat is also gone once its connection ends.
				Err(error) if unseated(&error) || self.seat_connection_ended() => Ok(Argument::Void),
				// A refusal a retry cannot change ends the leave here: no
				// later attempt sends it again, and its failure stays.
				Err(error) if final_refusal(&error) => {
					self.abandon();
					return Err(error);
				}
				result => result,
			};
			if !matches!(result?, Argument::Void) {
				return Err(loam::refusal(
					"membership retirement returned an invalid acknowledgment",
				));
			}
			*self.outcome.borrow_mut() = Outcome::Closed;
			self.entrance.take();
			return Ok(());
		}
	}
	/// Send the argument-free leave to the confirmed seat, or, when no seat
	/// was confirmed, the leave that names the join's token to the object
	/// that took the join.
	fn leave(&self, seat: Option<Ref>) -> Result<Observation> {
		let leave = rooms_application::protocol_data::LEAVE;
		if let Some(seat) = seat {
			let pending = self.host.send(&seat, leave, &[]);
			return Ok(Box::pin(async move { pending.await }));
		}
		let entrance = self.entrance.borrow();
		let entrance = entrance
			.as_ref()
			.ok_or_else(|| loam::refusal("the room entrance is no longer held"))?;
		let mut execution =
			entrance
				.continuation
				.execute(0, entrance.leave, &entrance.carried, entrance.reply_bytes)?;
		Ok(Box::pin(async move {
			match execution.completed().await? {
				loam::EffectResult::Ready(answer) => Ok(answer),
				loam::EffectResult::Unsent(error) | loam::EffectResult::Unknown(error) => Err(error),
				loam::EffectResult::Pending => Err(loam::refusal("the leave completed with no outcome")),
			}
		}))
	}
}

/// A sent room join's dispatch custody: target 0 is the object that took it.
struct Entrance {
	continuation: loam::Continuation,
	/// The reply bound the join was sent under, which its leave keeps.
	reply_bytes: usize,
	/// The leave that ends the join's seat, and the join's own arguments it
	/// carries.
	leave: &'static str,
	carried: Vec<Argument>,
}

/// Whether the room refused a leave because this connection holds no seat.
fn unseated(error: &glowcap::Error) -> bool {
	rooms_glowcap::client::binding_failure(error)
		.is_some_and(|failure| failure.code == rooms_application::failure::FailureCode::NotRoomMember)
}
/// Whether a leave's refusal stays the same on every retry: the place
/// answered with a coded refusal that is not a passing limit (an invitation
/// that has ended, say), or the object the leave names is gone. A refusal
/// with no code, a transport failure, or a busy server can change, so the
/// leave is tried again.
pub(in crate::session::managed) fn final_refusal(error: &glowcap::Error) -> bool {
	use rooms_application::failure::{Failure, Retry};
	if error.is_publication_not_found() {
		return true;
	}
	error
		.application_message()
		.and_then(Failure::parse)
		.is_some_and(|failure| !failure.code.admission() && failure.code.definition().retry != Retry::Soon)
}
/// `final_refusal` for the failure a retired membership's worker ended
/// with, whose leave is the worker's cleanup.
pub(in crate::session::managed) fn final_leave(error: &crate::Error) -> bool {
	match error {
		crate::Error::Captp(error) => final_refusal(error),
		crate::Error::Context { source, .. } => final_leave(source),
		crate::Error::Cleanup { cleanup, .. } => final_leave(cleanup),
		_ => false,
	}
}

/// Retain an observation view, never connection close authority. Host-retained
/// dials own the live channel. This fixed handle survives capability retirement.
pub(in crate::session::managed) fn exporter(host: &Host, target: &Ref) -> Result<Option<glowcap::Session>> {
	Ok(host.reference_session(target)?.map(|session| session.borrowed()))
}
