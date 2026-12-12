pub use rooms_application::server::rooms::author_presence::Presence as AskerPresence;
use tokio::sync::{mpsc, oneshot, watch};

/// Changes are hints until the same seat confirms an early expiry.
pub struct AskerWatch {
	pub changes: watch::Receiver<AskerPresence>,
	pub checks: mpsc::Sender<oneshot::Sender<AskerPresence>>,
}

impl AskerWatch {
	pub fn confirm(&self) -> Option<oneshot::Receiver<AskerPresence>> {
		let (answer, pending) = oneshot::channel();
		self.checks.try_send(answer).ok()?;
		Some(pending)
	}
}
