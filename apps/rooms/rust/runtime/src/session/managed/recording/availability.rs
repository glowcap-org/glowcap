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
	session: Option<Session>,
	reported: bool,
}
impl Availability {
	pub fn observe(&self, key: Option<FieldKey<ArchiveAccess>>, session: Option<Session>) {
		let mut selected = self.selected.borrow_mut();
		let Some(key) = key else {
			if selected.take().is_some() {
				self.changed.notify_waiters();
			}
			return;
		};
		if let Some(previous) = selected.as_ref()
			&& previous.key == key
			&& match (&previous.session, &session) {
				(Some(previous), Some(session)) => previous.same_connection(session),
				// A refresh can find no live exporter after routing retires
				// it. Preserve that session's pending end for this key.
				(_, None) => true,
				_ => false,
			} {
			return;
		}
		*selected = Some(Selection {
			key,
			session,
			reported: false,
		});
		self.changed.notify_waiters();
	}
	/// The retention worker takes the current connection's end once. A
	/// private lookup can finish after its caller's wait expires, so watch
	/// selection and transport.
	pub async fn ended(&self) -> FieldKey<ArchiveAccess> {
		loop {
			let changed = self.changed.notified();
			let session = self.selected.borrow().as_ref().and_then(|selected| {
				if selected.reported {
					return None;
				}
				selected.session.as_ref().map(Session::borrowed)
			});
			let Some(session) = session else {
				changed.await;
				continue;
			};
			tokio::select! {
				biased;
				_ = changed => {},
				_ = session.ended() => {
					let mut selected = self.selected.borrow_mut();
					if let Some(selected) = selected.as_mut()
						&& !selected.reported
						&& selected.session.as_ref().is_some_and(|current| current.same_connection(&session))
					{
						selected.reported = true;
						return selected.key;
					}
				}
			}
		}
	}
}

#[cfg(test)]
#[cfg(not(target_arch = "wasm32"))]
mod tests;
