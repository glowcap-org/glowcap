//! Serving one accepted partner to its end, and what a listening peer tells its
//! operator about the partners it holds.
use super::{CONNECTION_LIMIT, TransportError};
use glowcap::{ErrorKind, PendingWork, Session};
use std::fmt;

/// How an accepted partner's service ended when it did not end.
#[derive(Debug)]
pub struct Ended {
	/// Why serving stopped, when the partner did not merely leave.
	pub cause: Option<TransportError>,
	/// What closing the session left behind.
	pub cleanup: Option<TransportError>,
}

impl fmt::Display for Ended {
	fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
		match (&self.cause, &self.cleanup) {
			(Some(cause), None) => write!(f, "{cause}"),
			(None, Some(cleanup)) => write!(f, "closing the session failed: {cleanup}"),
			(Some(cause), Some(cleanup)) => write!(f, "{cause}; closing the session also failed: {cleanup}"),
			(None, None) => f.write_str("ended"),
		}
	}
}

/// Serve one accepted partner to its end. A partner that left, its
/// session closed or its connection lost under it, is not an outcome anyone
/// needs to hear. Anything else is the partner's business, returned so the
/// peer can report it, and never the peer's own failure.
pub async fn serve_partner(session: Session) -> Result<(), Ended> {
	serve_partner_until(session, std::future::pending()).await
}

/// Stop an accepted partner while keeping the shared Host alive. Retire its
/// admitted calls before the application releases their source attachment.
pub async fn serve_partner_until(session: Session, halt: impl std::future::Future<Output = ()>) -> Result<(), Ended> {
	let served = tokio::select! {
		_ = halt => Ok(()),
		served = session.serve() => served,
	};
	let closed = session.close(PendingWork::Cancel).await;
	let cause = match served {
		Ok(()) => None,
		Err(error) if left(&error) => None,
		Err(error) => Some(Box::new(error)),
	};
	let cleanup = match closed {
		Ok(()) => None,
		Err(error) if left(&error) => None,
		Err(error) => Some(Box::new(error)),
	};
	match (cause, cleanup) {
		(None, None) => Ok(()),
		(cause, cleanup) => Err(Ended { cause, cleanup }),
	}
}

/// A session that ended because the partner went away: closed cleanly, lost by
/// iroh, or discovered gone when TCP tried to flush its final write. The same
/// is true from the dialing side when the peer it reached has stopped.
pub fn left(error: &glowcap::Error) -> bool {
	if error.secondary_error_count() != 0 {
		return false;
	}
	match error.kind() {
		ErrorKind::Closed => true,
		ErrorKind::Io => error
			.message()
			.is_some_and(|message| message.ends_with("ConnectionLost") || message.ends_with("WriteFailed")),
		_ => false,
	}
}

/// What a serving loop tells its operator about partners and accepts, which
/// have no caller left to answer and never end the peer.
#[derive(Debug)]
pub enum PartnerNotice {
	/// An accepted connection ended for a reason other than the partner leaving.
	Ended(Ended),
	/// A task serving one accepted connection did not run to completion.
	TaskFailed(tokio::task::JoinError),
	/// The listener refused an accept for a passing reason. The peer asks again.
	AcceptRefused(TransportError),
	/// The listener holds `CONNECTION_LIMIT` connections, so the next partner
	/// waits until one ends.
	Crowded,
}

impl fmt::Display for PartnerNotice {
	fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
		match self {
			Self::Ended(ended) => write!(f, "a peer connection ended: {ended}"),
			Self::TaskFailed(cause) => write!(f, "a peer connection task failed: {cause}"),
			Self::AcceptRefused(cause) => write!(f, "accepting a connection failed, trying again: {cause}"),
			Self::Crowded => write!(
				f,
				"a listener holds {CONNECTION_LIMIT} connections, its limit, so new ones wait until one ends"
			),
		}
	}
}

/// Whether the operator was told that a listener holds as many connections as
/// it may. It is told once, and again only after half of them have left, so
/// partners taking turns at the limit do not repeat it.
#[derive(Default)]
pub struct Crowded(bool);
impl Crowded {
	/// Whether to tell the operator now, with `open` connections held.
	pub fn reached(&mut self, open: usize) -> bool {
		if open <= CONNECTION_LIMIT / 2 {
			self.0 = false;
		}
		open >= CONNECTION_LIMIT && !std::mem::replace(&mut self.0, true)
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn a_full_listener_is_told_once_until_half_have_left() {
		let mut crowded = Crowded::default();
		assert!(!crowded.reached(CONNECTION_LIMIT - 1));
		assert!(crowded.reached(CONNECTION_LIMIT));
		assert!(!crowded.reached(CONNECTION_LIMIT - 1));
		assert!(!crowded.reached(CONNECTION_LIMIT));
		assert!(!crowded.reached(CONNECTION_LIMIT / 2));
		assert!(crowded.reached(CONNECTION_LIMIT));
	}
}
