//! One selected archive's transport lifetime, observed independently of writes.
use glowcap::Session;
use rooms_application::content::session::custody::{ArchiveAccess, FieldKey};
use std::cell::RefCell;
use tokio::sync::Notify;

/// The recording supervisor shares one fixed cell with its private content
/// callback. It retains only the canonical field key and a borrowed exporter
/// Session shell, never archive authority or a URI. Selection replacement
/// releases that observation. Pending recordings keep their own exact writer.
/// The existing retention task waits on this session alongside its shared wake
/// feed, so monitoring adds no polling loop, task, or authority inventory.
#[derive(Default)]
pub(super) struct Availability {
	selected: RefCell<Option<Selection>>,
	changed: Notify,
}
struct Selection {
	key: FieldKey<ArchiveAccess>,
	session: Session,
	reported: bool,
}
impl Availability {
	pub fn observe(&self, key: Option<FieldKey<ArchiveAccess>>, session: Option<Session>) {
		let mut selected = self.selected.borrow_mut();
		// A refresh may find no live connection just as this selection ends.
		// Keep its end observable until the selection or connection changes.
		if let Some(previous) = selected.as_ref()
			&& Some(previous.key) == key
			&& session
				.as_ref()
				.is_none_or(|session| previous.session.same_connection(session))
		{
			return;
		}
		let next = key.zip(session).map(|(key, session)| Selection {
			key,
			session,
			reported: false,
		});
		if selected.is_none() && next.is_none() {
			return;
		}
		*selected = next;
		drop(selected);
		self.changed.notify_waiters();
	}
	/// The retention worker takes the current connection's end once. A
	/// private lookup can finish after its caller's wait expires, so watch
	/// selection and transport.
	pub async fn ended(&self) -> FieldKey<ArchiveAccess> {
		loop {
			let changed = self.changed.notified();
			let observation = self
				.selected
				.borrow()
				.as_ref()
				.filter(|selected| !selected.reported)
				.map(|selected| (selected.key, selected.session.borrowed()));
			let Some((key, session)) = observation else {
				changed.await;
				continue;
			};
			tokio::select! {
				biased;
				_ = changed => {},
				_ = session.ended() => {
					let mut selected = self.selected.borrow_mut();
					if let Some(selected) = selected.as_mut()
						&& selected.key == key && selected.session.same_connection(&session)
					{
						selected.reported = true;
						return key;
					}
				}
			}
		}
	}
}

#[cfg(test)]
#[cfg(not(target_arch = "wasm32"))]
mod tests;
