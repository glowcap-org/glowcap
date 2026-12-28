//! A file fetched to a path, ended by the caller's stop at its next read on
//! the session, never between its file steps. A fetch has no time limit of
//! its own: each read fails once the sender is silent for
//! `rooms_application::files::transfer::STALL_MS`, so a file that keeps
//! arriving is saved however long it takes.
use super::{Ask, Attached, map};
use crate::bot::rooms::{Attachment, RoomsError};
use rooms_services::session::attached;
use std::{path::Path, pin::pin};

impl Attached {
	/// Save `attachment` as `destination`, as [`crate::bot::rooms::Rooms::fetch`] says.
	pub(super) async fn fetched(
		&self,
		attachment: &Attachment,
		destination: &Path,
		stop: impl Future<Output = ()>,
	) -> Result<u64, RoomsError> {
		let mut stop = pin!(stop);
		let live = tokio::select! {
			biased;
			() = &mut stop => return Err(map::failure(attached::Error::Cancelled, Ask::Read)),
			live = self.live() => live?,
		};
		let cause = match live.view.fetch(attachment, destination, stop.as_mut()).await {
			Ok(saved) => return Ok(saved),
			Err(cause) => cause,
		};
		// Any other cause means the fetch never saw its stop, which can still
		// come. Closing a lost connection has no bound of its own, so the stop
		// cuts that wait too. When the cause says the connection is lost and
		// `self` still holds it, the first poll takes it and asks its Host to
		// close before any wait (`Host::close`), so a cut close leaves that
		// close running.
		if !matches!(cause, attached::Error::Cancelled) {
			tokio::select! {
				biased;
				() = self.lost(&live, &cause) => {}
				() = stop => {}
			}
		}
		Err(map::failure(cause, Ask::Read))
	}
}
