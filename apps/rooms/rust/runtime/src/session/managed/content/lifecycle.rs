//! Workspace admission and refusal reporting share the owner's lifetime.
use super::{SessionContent, State, receipts, refuse};
use glowcap::Result;
use rooms_glowcap::client::{Deadline, Tasks};

impl<P: Tasks + Deadline + Clone + 'static> SessionContent<P> {
	pub(super) fn owner(&self, verb: &str) -> Result<std::rc::Rc<State<P>>> {
		let owner = self.0.upgrade().ok_or_else(|| refuse("session owner is closed"))?;
		if owner.closing.get()
			&& !matches!(
				verb,
				"settle-effect"
					| receipts::SETTLEMENT_STATUS
					| "settle-history-erasure"
					| "retention-intent"
					| "observe-archive-connection"
					| "bridge-witnesses"
					| "accept-direct-introduction"
					| "adopt-direct-route"
					| "continue-workspace"
			) {
			return Err(refuse("session is closing"));
		}
		Ok(owner)
	}
	/// The session tells its failure reporter about a refused callback the
	/// caller reads only as a bare refusal. `Refusals` owns what is reported.
	pub(super) fn report_refusal(&self, verb: &str, error: &glowcap::Error) {
		let Some(owner) = self.0.upgrade() else { return };
		// A closing session refuses these verbs as part of shutdown.
		if owner.closing.get() {
			return;
		}
		let reporting = owner.writer.trouble.borrow().is_some();
		owner.refusals.report(verb, error, reporting, &|scope, error| {
			owner.writer.report(scope, error)
		});
	}
}
