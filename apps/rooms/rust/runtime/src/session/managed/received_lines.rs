//! Received direct lines share callback admission and the session task owner.
//! A displayed line handle requests retirement. The session drains its worker.
use super::{InboxOrigin, Membership, Session, inbox, supervision};
use glowcap::{Behavior, Ref, Result, loam};
use rooms_application::room::message::LineId;
use rooms_glowcap::client::{Deadline, Tasks};
use std::{
	collections::BTreeMap,
	rc::{Rc, Weak},
};
mod memory;
pub use memory::{LineMemory, LineResize};

/// The most received direct lines a session keeps open to their authors'
/// edits and withdrawals. A line past it retires the oldest.
pub const EDITABLE_LINES: usize = 256;
/// The window's share of the line budget. The rest covers lines that are
/// still retiring and lines a refile grows.
const EDITABLE_BYTES: usize = memory::MAX_BYTES / 2;

/// The received direct lines their authors can still change, oldest first.
/// Keeping a line never fails: the oldest give up their place, so a session
/// goes on receiving for as long as it runs.
pub(super) struct Window<P: Tasks> {
	lines: BTreeMap<u64, Rc<ReceivedLine<P>>>,
	bytes: usize,
}
impl<P: Tasks> Default for Window<P> {
	fn default() -> Self {
		Self {
			lines: BTreeMap::new(),
			bytes: 0,
		}
	}
}
impl<P: Tasks> Window<P> {
	pub(super) fn keep(&mut self, line: Rc<ReceivedLine<P>>) {
		self.bytes += line.charged;
		if let Some(replaced) = self.lines.insert(line.id.get(), line) {
			self.release(&replaced);
		}
		while self.lines.len() > EDITABLE_LINES || (self.bytes > EDITABLE_BYTES && self.lines.len() > 1) {
			let Some((_, oldest)) = self.lines.pop_first() else {
				return;
			};
			self.release(&oldest);
		}
	}
	pub(super) fn withdraw(&mut self, id: u64) {
		if let Some(line) = self.lines.remove(&id) {
			self.release(&line);
		}
	}
	pub(super) fn close(&mut self) {
		for line in std::mem::take(&mut self.lines).into_values() {
			self.release(&line);
		}
	}
	fn release(&mut self, line: &ReceivedLine<P>) {
		self.bytes -= line.charged;
		line.retire();
	}
}

pub struct LineReceiver<P: Tasks + Deadline + Clone + 'static>(Weak<super::State<P>>);
impl<P: Tasks + Deadline + Clone + 'static> LineReceiver<P> {
	pub fn receive(
		&self,
		origin: InboxOrigin,
		retained_bytes: usize,
		build: impl FnOnce(LineId, LineMemory) -> core::result::Result<Behavior, String>,
	) -> Result<ReceivedLine<P>> {
		Session {
			state: self
				.0
				.upgrade()
				.ok_or_else(|| loam::refusal("direct line session has closed"))?,
		}
		.receive_line(origin, retained_bytes, build)
	}
}
pub struct ReceivedLine<P: Tasks> {
	id: LineId,
	reference: Ref,
	lifetime: Membership<P>,
	/// What the line was charged when it was received.
	charged: usize,
}
impl<P: Tasks> ReceivedLine<P> {
	pub fn id(&self) -> LineId {
		self.id
	}
	pub fn reference(&self) -> &Ref {
		&self.reference
	}
	pub fn retire(&self) {
		self.lifetime.request_close();
	}
	pub async fn close(&self) -> core::result::Result<(), crate::Error> {
		self.retire();
		self.lifetime.ended().await
	}
}
impl<P: Tasks + Deadline + Clone + 'static> Session<P> {
	pub fn line_receiver(&self) -> LineReceiver<P> {
		LineReceiver(Rc::downgrade(&self.state))
	}
	/// The trusted consumer derives retained_bytes from its behavior's metadata
	/// and files. Admission charges that material before construction. Queue and
	/// actor counts also share the session's callback budget. Refile must reserve
	/// its full resulting metadata through LineMemory before committing. No
	/// payload bytes are assembled. The charge survives actual worker retirement.
	pub fn receive_line(
		&self,
		origin: InboxOrigin,
		retained_bytes: usize,
		build: impl FnOnce(LineId, LineMemory) -> core::result::Result<Behavior, String>,
	) -> Result<ReceivedLine<P>> {
		if self.state.closing.get() || !origin.is_open() {
			return Err(loam::refusal("direct line owner is closed"));
		}
		let id =
			LineId::new(self.state.next_line.get()).ok_or_else(|| loam::refusal("direct line identities exhausted"))?;
		let charge = LineMemory::reserve(
			self.state.line_bytes.clone(),
			retained_bytes,
			size_of::<ReceivedLine<P>>(),
		)?;
		let charged = charge.bytes();
		let mut behavior = build(id, charge.clone()).map_err(loam::refusal)?;
		let mut inbox = inbox::open_line(
			&self.state.writer.host,
			self.state.platform.clone(),
			origin,
			self.state.inboxes.clone(),
			Box::new(move |verb, args| {
				let _retained = &charge;
				behavior(verb, args)
			}),
		)?;
		// Zero is the exhausted sentinel refused by LineId::new on the next call.
		self.state.next_line.set(id.get().wrapping_add(1));
		let reference = inbox.reference().clone();
		let lifetime = supervision::spawn(
			&self.state.platform,
			&self.state.lines,
			format!("line-{}", id.get()),
			None,
			move |mut signals| async move {
				signals.ready.send_replace(Some(Ok(())));
				loop {
					if !*signals.stopping.borrow_and_update() {
						let _ = signals.stopping.changed().await;
						continue;
					}
					match inbox.close().await {
						Ok(()) => return Ok(()),
						Err(error) => {
							signals.finished.send_replace(Some(Err(error.into())));
						}
					}
					let _ = signals.stopping.changed().await;
				}
			},
		);
		Ok(ReceivedLine {
			id,
			reference,
			lifetime,
			charged,
		})
	}
	pub async fn close_received_lines(&self) -> core::result::Result<(), crate::Error> {
		self.state.lines.close_all().await
	}
}
