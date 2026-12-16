//! The session's request places that background membership work shares.
//! Once a membership is ready, each standing or profile change and each
//! resend holds one of the session's request places from send until the
//! outcome settles. Together they hold at most half of them, so however many
//! rooms stall, the other half stays free for what the person starts: posts,
//! and joins, registrations, openings, and retries with the standing and
//! profile a join sends first, which take a place the way a post does. A
//! background change that finds every place held waits for the next one. A
//! resend that a room's delivery starts finds none and sends nothing.
//!
//! A place stays charged until its receipt is released. A worker that ends
//! with a change whose release the session refused leaves the place here
//! under the change's operation, and the abandoned receipt owner
//! (`abandoned_receipts.rs`) gives it back once it releases that receipt, or
//! once a sweep finds that the receipt holds its place no more.
//!
//! A session can start with receipts that a closed session's workers left
//! paused. Until the owner's first sweep has run, or one observation bound
//! has passed, no place is handed out, so those leftovers are released before
//! background work could be refused for want of a place. A leftover that
//! sweep cannot release is charged here until a later sweep does.
//!
//! What the person starts waits for no sweep. A closed session's background
//! work held at most half the places, so the person's half is free when the
//! session opens, and a join starts the way a post does. The sweep touches
//! only receipts of workers this session does not run, so a join racing it
//! loses nothing.
use rooms_application::content::session::{custody, effects::OBSERVATION_MS};
use rooms_glowcap::client::Deadline;
use std::{
	cell::{Cell, RefCell},
	collections::BTreeMap,
	future::Future,
	rc::Rc,
};
use tokio::sync::Notify;

/// The most request places background membership work holds at once.
pub(super) const MAX_HELD: usize = custody::MAX_EFFECTS / 2;

/// Whose request places a membership change takes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Side {
	/// Part of what the person started, such as the standing a join sends
	/// first, which takes a place the way a post does.
	Person,
	/// Background work, which takes one of the membership places.
	Background,
}

/// The background membership places of one session, which every membership
/// worker shares.
#[derive(Default)]
pub(in crate::session::managed) struct Places {
	held: Cell<usize>,
	freed: Notify,
	/// Whether the abandoned receipt owner's first sweep has run.
	swept: Cell<bool>,
	opened: Notify,
	/// Places whose receipts an ended worker left unreleased, by operation.
	left: RefCell<BTreeMap<String, Place>>,
}
impl Places {
	/// A place, if one is free now.
	pub(super) fn take(self: &Rc<Self>) -> Option<Place> {
		let held = self.held.get();
		(self.swept.get() && held < MAX_HELD).then(|| self.charge())
	}
	/// The next place that is free. A waiter dropped after its wake passes the
	/// wake on to the next waiter (`Notify::notify_one`).
	pub(super) async fn next(self: &Rc<Self>) -> Place {
		loop {
			if let Some(place) = self.take() {
				return place;
			}
			if self.swept.get() {
				self.freed.notified().await;
			} else {
				self.opened.notified().await;
			}
		}
	}
	/// Run a `sweep` of abandoned receipts. The places open once the first
	/// sweep ends or once one observation bound passes, whichever is first,
	/// and a sweep still running then goes on and releases what it finds.
	pub(in crate::session::managed) async fn sweep<T>(
		&self,
		timer: &impl Deadline,
		sweep: impl Future<Output = T>,
	) -> T {
		if self.swept.get() {
			return sweep.await;
		}
		let mut sweep = core::pin::pin!(sweep);
		let within = timer.within(OBSERVATION_MS, sweep.as_mut()).await;
		self.open();
		match within {
			Some(swept) => swept,
			None => sweep.await,
		}
	}
	/// Record that the first sweep has run, whatever it released.
	pub(in crate::session::managed) fn open(&self) {
		if !self.swept.replace(true) {
			self.opened.notify_waiters();
		}
	}
	/// Keep `place` charged until the receipt of `operation` is released.
	pub(super) fn leave(&self, operation: String, place: Place) {
		self.left.borrow_mut().insert(operation, place);
	}
	/// Charge a place to `operation`, whose receipt a sweep could not
	/// release, past the cap if it must, so the count stays true.
	pub(in crate::session::managed) fn keep(self: &Rc<Self>, operation: &str) {
		if !self.left.borrow().contains_key(operation) {
			let place = self.charge();
			self.left.borrow_mut().insert(operation.into(), place);
		}
	}
	/// The operations charged here now.
	pub(in crate::session::managed) fn charged(&self) -> Vec<String> {
		self.left.borrow().keys().cloned().collect()
	}
	/// Give back the place of each of `charged` whose receipt a later listing
	/// of the receipts that hold their place no longer `holds`. One released
	/// or evicted by another path, or settled and adopted, holds no place. A
	/// charge left after `charged` was read waits for the next sweep, whose
	/// listing it predates.
	pub(in crate::session::managed) fn vanished(&self, charged: &[String], holds: impl Fn(&str) -> bool) {
		for operation in charged.iter().filter(|operation| !holds(operation)) {
			self.released(operation);
		}
	}
	/// Give back the place `operation` was charged, now that its receipt is
	/// released.
	pub(in crate::session::managed) fn released(&self, operation: &str) {
		let place = self.left.borrow_mut().remove(operation);
		drop(place);
	}
	fn charge(self: &Rc<Self>) -> Place {
		self.held.set(self.held.get() + 1);
		Place(self.clone())
	}
}

/// One change's place, given back when it drops.
pub(super) struct Place(Rc<Places>);
impl Drop for Place {
	fn drop(&mut self) {
		let places = &self.0;
		places.held.set(places.held.get().saturating_sub(1));
		places.freed.notify_one();
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use core::{future::Future, task::Poll};

	async fn pending(mut future: core::pin::Pin<&mut impl Future>) -> bool {
		core::future::poll_fn(|cx| Poll::Ready(future.as_mut().poll(cx).is_pending())).await
	}

	#[tokio::test]
	async fn background_work_holds_at_most_half_the_sessions_places() {
		let places: Rc<Places> = Rc::default();
		places.open();
		let mut held: Vec<Place> = (0..MAX_HELD).filter_map(|_| places.take()).collect();
		assert_eq!(held.len(), MAX_HELD);
		assert!(places.take().is_none(), "a resend finds every place held");
		let waiting = places.next();
		tokio::pin!(waiting);
		assert!(pending(waiting.as_mut()).await, "a first change waits for a place");
		held.pop();
		held.push(waiting.await);
		assert!(places.take().is_none(), "the settled change's place went to the waiter");
		held.clear();
		assert!(places.take().is_some(), "settled changes give their places back");
	}

	/// A timer whose bound has always passed.
	struct Passed;
	impl Deadline for Passed {
		fn monotonic_millis(&self) -> u64 {
			0
		}
		async fn within<T>(&self, _: u64, _: impl Future<Output = T>) -> Option<T> {
			None
		}
	}

	#[tokio::test]
	async fn background_work_waits_for_the_first_sweep_within_its_bound() {
		let places: Rc<Places> = Rc::default();
		assert!(places.take().is_none());
		let waiting = places.next();
		tokio::pin!(waiting);
		assert!(pending(waiting.as_mut()).await, "a change waits for the first sweep");
		let (finish, finished) = tokio::sync::oneshot::channel::<()>();
		let sweeping = places.sweep(&Passed, finished);
		tokio::pin!(sweeping);
		assert!(pending(sweeping.as_mut()).await, "the sweep goes on past its bound");
		let opened = tokio::time::timeout(core::time::Duration::from_secs(1), waiting).await;
		assert!(opened.is_ok(), "the places open once the bound passes");
		finish.send(()).unwrap();
		sweeping.await.unwrap();
	}

	#[tokio::test]
	async fn a_place_stays_charged_until_its_receipt_is_released() {
		let places: Rc<Places> = Rc::default();
		places.open();
		let place = places.take().unwrap();
		places.leave("membership-a:preference:1".into(), place);
		for leftover in ["membership-b:preference:1", "membership-b:preference:1"] {
			places.keep(leftover);
		}
		assert_eq!(places.held.get(), 2, "a leftover is charged once");
		places.released("membership-a:preference:1");
		places.released("membership-b:preference:1");
		places.released("say-1");
		assert_eq!(places.held.get(), 0);
	}

	#[tokio::test]
	async fn a_sweep_gives_back_a_place_whose_receipt_vanished() {
		let places: Rc<Places> = Rc::default();
		places.open();
		for operation in ["membership-a:preference:1", "membership-b:preference:1"] {
			places.keep(operation);
		}
		let charged = places.charged();
		places.keep("membership-c:preference:1");
		places.vanished(&charged, |operation| operation == "membership-b:preference:1");
		assert_eq!(
			places.charged(),
			["membership-b:preference:1", "membership-c:preference:1"],
			"a vanished receipt's place is free, and one charged after the listing stays"
		);
		assert_eq!(places.held.get(), 2);
	}
}
