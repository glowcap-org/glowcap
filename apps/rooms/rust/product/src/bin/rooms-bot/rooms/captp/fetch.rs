//! A file fetched to a path, ended by the caller's stop or by the file's own
//! time limit at its next read on the session, never between its file steps.
use super::{Ask, Attached, map};
use crate::bot::rooms::{Attachment, FETCH_DEADLINE, RoomsError, RoomsErrorKind};
use rooms_services::session::attached;
use std::{cell::Cell, path::Path, pin::pin};
use tokio::time::sleep;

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
			() = &mut stop => return Err(told(attached::Error::Cancelled, false)),
			live = self.live() => live?,
		};
		// The file's own time limit ends the fetch the way the caller's stop
		// does, at its next read, and is told as the limit it is.
		let late = Cell::new(false);
		let mut ended = pin!(async {
			tokio::select! {
				biased;
				() = stop => {}
				() = sleep(FETCH_DEADLINE) => late.set(true),
			}
		});
		let cause = match live.view.fetch(attachment, destination, ended.as_mut()).await {
			Ok(saved) => return Ok(saved),
			Err(cause) => cause,
		};
		// Any other cause means the fetch never saw its end, which can still
		// come. Closing a lost connection has no bound of its own, so the end
		// cuts that wait too. When the cause says the connection is lost and
		// `self` still holds it, the first poll takes it and asks its Host to
		// close before any wait (`Host::close`), so a cut close leaves that
		// close running.
		if !matches!(cause, attached::Error::Cancelled) {
			tokio::select! {
				biased;
				() = self.lost(&live, &cause) => {}
				() = ended => {}
			}
		}
		Err(told(cause, late.get()))
	}
}

/// What the person is told of a fetch that failed for `cause`, `late` when
/// the file's own time limit ended it.
fn told(cause: attached::Error, late: bool) -> RoomsError {
	match cause {
		attached::Error::Cancelled if late => RoomsError::new(
			RoomsErrorKind::Unreachable,
			format!("the file did not arrive within {} seconds", FETCH_DEADLINE.as_secs()),
		),
		cause => map::failure(cause, Ask::Read),
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	/// The caller's stop, which also carries the time the turn gives its
	/// files, is told as a stop. The file's own limit is told as that limit.
	#[test]
	fn a_stop_and_the_files_own_limit_are_told_apart() {
		let stopped = told(attached::Error::Cancelled, false);
		assert_eq!(stopped.kind, RoomsErrorKind::Unreachable);
		assert!(stopped.to_string().contains("the fetch was stopped"), "{stopped}");
		let late = told(attached::Error::Cancelled, true);
		assert_eq!(late.kind, RoomsErrorKind::Unreachable);
		assert!(late.to_string().contains("did not arrive within 120 seconds"), "{late}");
	}
}
