//! Work a session's actor finishes after its turn: the waits it runs and
//! the answers they settle.
//!
//! An actor that cannot answer in its turn defers the answer and settles it
//! from a wait. A wait runs to its own end and forgets itself. Its owner
//! takes a permit before it commits to the work, refuses past its bound, and
//! waits for every wait at close.
use rooms_glowcap::client::Tasks;
use std::{
	cell::{Cell, RefCell},
	collections::BTreeMap,
	future::Future,
	rc::Rc,
};
use tokio::sync::Notify;

/// The waits one owner runs, at most `most` at once.
pub(super) struct Waits<P: Tasks> {
	most: usize,
	running: RefCell<BTreeMap<u64, P::Task>>,
	permitted: Cell<usize>,
	next: Cell<u64>,
	changed: Notify,
}

/// Room for one wait, held from the refusal point to the spawn.
pub(super) struct Permit<P: Tasks>(Rc<Waits<P>>);

impl<P: Tasks> Waits<P> {
	pub(super) fn new(most: usize) -> Rc<Self> {
		Rc::new(Self {
			most,
			running: RefCell::new(BTreeMap::new()),
			permitted: Cell::new(0),
			next: Cell::new(0),
			changed: Notify::new(),
		})
	}
	/// Room for one more wait, or nothing at the bound.
	pub(super) fn permit(self: &Rc<Self>) -> Option<Permit<P>> {
		if self.running.borrow().len() + self.permitted.get() >= self.most {
			return None;
		}
		self.permitted.set(self.permitted.get() + 1);
		Some(Permit(self.clone()))
	}
	pub(super) fn is_empty(&self) -> bool {
		self.running.borrow().is_empty()
	}
	/// Wait until no wait runs.
	pub(super) async fn drained(&self) {
		loop {
			let changed = self.changed.notified();
			tokio::pin!(changed);
			changed.as_mut().enable();
			if self.is_empty() {
				return;
			}
			changed.await;
		}
	}
}

impl<P: Tasks + 'static> Permit<P> {
	/// Run `work` to its end under this permit.
	pub(super) fn run(self, platform: &P, work: impl Future<Output = ()> + 'static) {
		let waits = &self.0;
		let id = waits.next.get();
		waits.next.set(id.wrapping_add(1));
		let weak = Rc::downgrade(waits);
		let task = platform.spawn(async move {
			work.await;
			if let Some(waits) = weak.upgrade() {
				waits.running.borrow_mut().remove(&id);
				waits.changed.notify_waiters();
			}
		});
		waits.running.borrow_mut().insert(id, task);
	}
}
impl<P: Tasks> Drop for Permit<P> {
	fn drop(&mut self) {
		self.0.permitted.set(self.0.permitted.get() - 1);
	}
}
