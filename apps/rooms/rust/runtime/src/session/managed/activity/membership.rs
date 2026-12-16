//! The session's latest membership report, held beside the journal. Each
//! report replaces the one before, so a reader meets the newest report once,
//! in id order, and no backlog eviction drops it. Every page reads it this
//! way, the owner's and each attached one.
use super::*;
use serde_json::json;

impl<P: Tasks + Deadline + Clone + 'static> Activity<P> {
	/// Hold `report`, the data of the supervision of the workspace `source`
	/// serves, as the newest membership report. An unchanged report keeps
	/// the one held.
	pub(in crate::session::managed) fn report_membership(&self, report: serde_json::Value, source: Ref) {
		if self.closed.get() {
			return;
		}
		let data = json!({"target":{"kind":"session","id":""},"notice":{"kind":"membership","report":report},
			"mentions":rooms_application::room::mentions::Mentions::default()})
		.to_string();
		if self
			.report
			.borrow()
			.as_ref()
			.is_some_and(|held| held.event.data == data)
		{
			return;
		}
		let Ok(at) = (self.clock)(&self.platform) else {
			// tolerant: a report with no wall time waits for the next one,
			// which every pass makes.
			return;
		};
		let id = self.next.get();
		let Some(next) = id.checked_add(1) else { return };
		self.next.set(next);
		*self.report.borrow_mut() = Some(Entry {
			id,
			at,
			event: Rc::new(Event {
				data,
				history: History::None.into(),
				origin: Origin::Session { source },
				files: Vec::new(),
				incoming: None,
				line: None,
				charge: None,
			}),
			files: Vec::new(),
		});
		self.changed.notify_waiters();
	}
	/// The held report when a reader at `cursor` has not read it.
	pub(super) fn report_after(&self, cursor: u64) -> Option<(u64, Accepted<P>)> {
		self.report
			.borrow()
			.as_ref()
			.filter(|entry| entry.id > cursor)
			.map(|entry| {
				(
					entry.id,
					Accepted {
						at: entry.at,
						event: entry.event.clone(),
					},
				)
			})
	}
}
