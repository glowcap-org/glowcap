//! A file fetched to a path, ended by the caller's stop or by the file's own
//! time limit at its next read on the session, never between its file steps.
use super::{Ask, Attached, map};
use crate::bot::rooms::{Attachment, FETCH_DEADLINE, RoomsError, RoomsErrorKind};
use rooms_services::session::attached;
use std::{cell::Cell, path::Path};
use tokio::time::sleep;

impl Attached {
	/// Save `attachment` as `destination`, as [`crate::bot::rooms::Rooms::fetch`] says.
	pub(super) async fn fetched(
		&self,
		attachment: &Attachment,
		destination: &Path,
		stop: impl Future<Output = ()>,
	) -> Result<u64, RoomsError> {
		let mut stop = std::pin::pin!(stop);
		let live = tokio::select! {
			biased;
			() = &mut stop => return Err(map::failure(attached::Error::Cancelled, Ask::Read)),
			live = self.live() => live?,
		};
		// The file's own time limit ends the fetch the way the caller's stop
		// does, at its next read, and is told as the limit it is.
		let late = Cell::new(false);
		let ended = async {
			tokio::select! {
				biased;
				() = stop => {}
				() = sleep(FETCH_DEADLINE) => late.set(true),
			}
		};
		match live.view.fetch(attachment, destination, ended).await {
			Ok(saved) => Ok(saved),
			Err(attached::Error::Cancelled) if late.get() => Err(RoomsError::new(
				RoomsErrorKind::Unreachable,
				format!("the file did not arrive within {} seconds", FETCH_DEADLINE.as_secs()),
			)),
			Err(cause) => Err(self.failed(&live, cause, Ask::Read).await),
		}
	}
}
