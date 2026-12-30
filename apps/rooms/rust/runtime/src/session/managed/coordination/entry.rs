//! One saved row's worker, and the seat it takes over.
//!
//! A room keeps the seat it has until the next worker is seated. The server
//! replaces a seat in place when the same connection joins again, so nobody
//! leaves a room by changing how they are in it.
use super::*;

/// A start refused for a reason that stands is kept as the refusal, so no
/// recovery wake dials the address again.
pub(super) struct Entry<P: Tasks> {
	pub(super) origin: Origin,
	pub(super) worker: Worker<P>,
	/// The worker whose seat holds the room until `worker` has its own.
	pub(super) seated: Option<Membership<P>>,
}
pub(super) enum Worker<P: Tasks> {
	/// The next reconciliation starts it, while `seated` holds the room.
	Due,
	Refused(crate::Error),
	Running(Membership<P>),
}
impl<P: Tasks> Entry<P> {
	pub(super) fn is_due(&self) -> bool {
		matches!(self.worker, Worker::Due)
	}
	pub(super) fn is_seated(&self) -> bool {
		matches!(&self.worker, Worker::Running(membership) if membership.is_live())
	}
	pub(super) fn holds_seat(&self) -> bool {
		self.seated.is_some() || matches!(self.worker, Worker::Running(_))
	}
	/// Make the worker due again, and say whether a seat still holds the room.
	/// Without one there is nothing to keep.
	pub(super) fn vacate(&mut self) -> bool {
		self.worker = Worker::Due;
		self.seated.is_some()
	}
	/// Clear the worker for its successor. A seated one keeps its seat until
	/// then. One that never sat is closed, or its refusal dropped, and an
	/// earlier seat stays.
	pub(super) async fn make_way(&mut self) -> Result<()> {
		if self.is_seated() {
			self.close_seated().await?;
			if let Worker::Running(seated) = std::mem::replace(&mut self.worker, Worker::Due) {
				self.seated = Some(seated);
			}
			return Ok(());
		}
		self.close_worker().await
	}
	pub(super) async fn close_seated(&mut self) -> Result<()> {
		if let Some(seated) = &mut self.seated {
			seated.close().await?;
			self.seated = None;
		}
		Ok(())
	}
	async fn close_worker(&mut self) -> Result<()> {
		if let Worker::Running(membership) = &mut self.worker {
			membership.close().await?;
		}
		self.worker = Worker::Due;
		Ok(())
	}
	/// A failed close keeps its worker here, and the other is closed anyway.
	pub(super) async fn close(&mut self) -> Result<()> {
		let worker = self.close_worker().await;
		crate::cleanup::combine(worker, self.close_seated().await)
	}
	/// Let go of a worker that ended by itself. False when nothing is left.
	pub(super) fn stands(&mut self) -> bool {
		if self.seated.as_ref().is_some_and(|seated| !seated.is_active()) {
			self.seated = None;
		}
		match &self.worker {
			Worker::Due => self.seated.is_some(),
			Worker::Refused(_) => true,
			Worker::Running(membership) => membership.is_active() || self.vacate(),
		}
	}
}
