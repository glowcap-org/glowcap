//! Applying what the table has due, and the timer that wakes a resting
//! owner when it is due.
use super::{Out, Owner};
use rooms_glowcap::client::{Deadline, Tasks};

/// What the expiry timer waits for: nothing comes, so it ends at its bound.
enum Due {}

impl<P: Tasks + Deadline + Clone + 'static> Owner<P> {
	/// Withdraw the closed objects and refuse the calls the table has due.
	pub(super) fn expire(&self) {
		let now = self.platform.monotonic_millis();
		if self.table.borrow().next_expiry().is_none_or(|at| at > now) {
			return;
		}
		let mut out = Out::<P>::default();
		self.table.borrow_mut().expire(now, &mut out);
		self.apply(out);
	}
	/// Wake a resting owner at the table's next expiry. One that applies
	/// its queue expires what is due each time round.
	pub(super) fn arm(&self) {
		let next = self.table.borrow().next_expiry();
		let mut expiry = self.expiry.borrow_mut();
		if expiry.as_ref().map(|(at, _)| *at) == next {
			return;
		}
		*expiry = next.map(|at| {
			let wait = at.saturating_sub(self.platform.monotonic_millis());
			let (this, platform) = (self.this.clone(), self.platform.clone());
			let waiting = self.platform.spawn(async move {
				platform.within(wait, std::future::pending::<Due>()).await;
				if let Some(owner) = this.upgrade() {
					let fired = owner.expiry.borrow_mut().take();
					owner.wake();
					drop(fired);
				}
			});
			(at, waiting)
		});
	}
}
