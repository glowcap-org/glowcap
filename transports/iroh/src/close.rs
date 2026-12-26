//! Endpoint close: the one close an endpoint runs, and how long its release
//! waits for that close.

use super::{CLOSE_DRAIN_TIMEOUT, RuntimeOwner};
use glowcap_sidecar_runtime::TaskFailure;
use iroh::Endpoint;
use std::sync::mpsc::{Receiver, RecvTimeoutError, sync_channel};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

/// How long release waits for the close of an endpoint that has received no
/// datagram. Such an endpoint has no peer to acknowledge anything, so all the
/// wait must cover is each queued close notice reaching the socket: one poll of
/// the connection and socket tasks. iroh allows its socket task 100 ms to stop
/// at the end of a close, and a loaded host gets the same allowance here. The
/// drain it replaces is QUIC's close timer, which takes about three seconds
/// for a connection with no round trip measured.
pub(crate) const SILENT_CLOSE_TIMEOUT: Duration = Duration::from_millis(100);

/// The endpoint's single close. iroh runs only the first `Endpoint::close` and
/// returns at once from any later one, so a second call says nothing about
/// whether the first has finished. Everyone who needs the close to finish waits
/// here, on the completion of the task that runs it.
#[derive(Default)]
pub(crate) struct EndpointClose {
	finished: OnceLock<Mutex<Receiver<()>>>,
}

impl EndpointClose {
	/// Start the close unless one has started, and return its completion.
	pub(crate) fn start(&self, ep: &Endpoint, rt: &RuntimeOwner) -> &Mutex<Receiver<()>> {
		self.finished.get_or_init(|| {
			let ep = ep.clone();
			let (finished_tx, finished_rx) = sync_channel(1);
			drop(rt.spawn(async move {
				ep.close().await;
				// tolerant: only a release that stopped waiting has dropped the receiver, and it needs no completion.
				let _ = finished_tx.send(());
			}));
			Mutex::new(finished_rx)
		})
	}

	/// Start or join the close and wait for it to finish: `CLOSE_DRAIN_TIMEOUT`
	/// at most, or `SILENT_CLOSE_TIMEOUT` while the endpoint has never received
	/// a datagram. An error means the close panicked. Only endpoint release
	/// calls this, once, because it consumes the completion.
	pub(crate) fn wait(&self, ep: &Endpoint, rt: &RuntimeOwner) -> Result<(), TaskFailure> {
		let deadline = Instant::now() + CLOSE_DRAIN_TIMEOUT;
		let finished = self
			.start(ep, rt)
			.lock()
			.unwrap_or_else(|poisoned| poisoned.into_inner());
		let outcome = match finished.recv_timeout(SILENT_CLOSE_TIMEOUT) {
			Err(RecvTimeoutError::Timeout) if may_have_peer(ep) => {
				finished.recv_timeout(deadline.saturating_duration_since(Instant::now()))
			}
			outcome => outcome,
		};
		match outcome {
			// tolerant: a close that no peer acknowledges within the bound is the
			// peer's silence, not this teardown's failure. A peer that closed at the
			// same moment and then released its endpoint keeps our connection
			// draining until noq's close timer, and that peer learns nothing more
			// from waiting longer.
			Ok(()) | Err(RecvTimeoutError::Timeout) => Ok(()),
			Err(RecvTimeoutError::Disconnected) => Err(TaskFailure),
		}
	}
}

/// Whether any peer could hold a connection to this endpoint. iroh counts each
/// datagram before the QUIC stack sees it, and no handshake, dialed or accepted,
/// completes without one. Zero therefore proves that every connection here is a
/// dial nobody answered. A datagram from anyone else, such as a relay's address
/// probe, also counts, which costs only the longer wait.
fn may_have_peer(ep: &Endpoint) -> bool {
	ep.metrics().socket.recv_datagrams.get() != 0
}
