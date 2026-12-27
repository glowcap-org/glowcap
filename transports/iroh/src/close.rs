//! Endpoint close: the one close an endpoint runs, and how long its release
//! waits for that close.

use super::CLOSE_DRAIN_TIMEOUT;
use glowcap_sidecar_runtime::TaskFailure;
use iroh::Endpoint;
use std::sync::{Arc, OnceLock};
use std::time::Duration;
use tokio::runtime::Handle;
use tokio::sync::{OnceCell, watch};
use tokio::time::{Instant, timeout, timeout_at};

/// How long release waits for the close of an endpoint that has received no
/// datagram. No handshake can have completed on such an endpoint, so each of its
/// connections is a dial still waiting for a first reply. The wait covers each
/// queued close notice reaching the socket: one poll of the connection and
/// socket tasks. iroh allows its socket task 100 ms to stop at the end of a
/// close, and a loaded host gets the same allowance here. The drain it replaces
/// is QUIC's close timer, which takes about three seconds for a connection with
/// no round trip measured.
///
/// A peer whose reply needs longer than this to arrive can pay for the short
/// wait. It may have received a dial's first datagram and hold a half-open
/// connection. The one close notice normally reaches it and ends that
/// connection. If that datagram is lost, nothing resends it once release has
/// dropped the runtime, and the peer holds the half-open connection until its
/// own handshake or idle timeout ends it.
pub(crate) const SILENT_CLOSE_TIMEOUT: Duration = Duration::from_millis(100);

/// The endpoint's single close. iroh runs only the first `Endpoint::close` and
/// returns at once from any later one, so a second call says nothing about
/// whether the first has finished. Everyone who needs the close to finish waits
/// here, on the completion of the task that runs it. The first waiter spends
/// the bound and every later one reads what it found.
#[derive(Default)]
pub(crate) struct EndpointClose {
	finished: OnceLock<watch::Receiver<bool>>,
	outcome: OnceCell<Result<(), TaskFailure>>,
}

impl EndpointClose {
	/// Start the close unless one has started, and return its completion.
	pub(crate) fn start(&self, ep: &Endpoint, rt: &Handle) -> watch::Receiver<bool> {
		self.finished
			.get_or_init(|| {
				let ep = ep.clone();
				let (finished_tx, finished_rx) = watch::channel(false);
				drop(rt.spawn(async move {
					ep.close().await;
					finished_tx.send_replace(true);
				}));
				finished_rx
			})
			.clone()
	}

	/// Start or join the close and wait for it to finish: `CLOSE_DRAIN_TIMEOUT`
	/// at most, or `SILENT_CLOSE_TIMEOUT` when the endpoint has still received no
	/// datagram by then. An error means the close panicked. A waiter that
	/// arrives during another's wait joins it, and one that arrives after reads
	/// its outcome without waiting.
	pub(crate) async fn wait(&self, ep: &Endpoint, rt: &Handle) -> Result<(), TaskFailure> {
		self.wait_with_silent_bound(SILENT_CLOSE_TIMEOUT, ep, rt).await
	}

	/// `wait` for a caller that must park its own thread. The endpoint's
	/// runtime polls the wait and this thread waits on a channel, because the
	/// caller may itself be inside a Tokio runtime that refuses to block. A
	/// caller on a runtime worker holds that worker for the wait, as the
	/// writers' wait before it does.
	pub(crate) fn wait_blocking(self: &Arc<Self>, ep: &Endpoint, rt: &Handle) -> Result<(), TaskFailure> {
		let (done, outcome) = std::sync::mpsc::sync_channel(1);
		let (close, ep, handle) = (self.clone(), ep.clone(), rt.clone());
		drop(rt.spawn(async move {
			// best-effort: the receiver outlives this send, since the caller waits for it.
			let _ = done.send(close.wait(&ep, &handle).await);
		}));
		outcome.recv().unwrap_or(Err(TaskFailure))
	}

	/// `wait` with the bound for a silent endpoint given by the caller, so a test
	/// can leave a loaded host enough time to deliver a datagram inside it.
	pub(crate) async fn wait_with_silent_bound(
		&self,
		silent_bound: Duration,
		ep: &Endpoint,
		rt: &Handle,
	) -> Result<(), TaskFailure> {
		*self
			.outcome
			.get_or_init(|| async {
				let deadline = Instant::now() + CLOSE_DRAIN_TIMEOUT;
				let mut finished = self.start(ep, rt);
				let mut closed = std::pin::pin!(async { finished.wait_for(|done| *done).await.map(drop) });
				let outcome = match timeout(silent_bound, closed.as_mut()).await {
					Err(_) if has_received_datagram(ep) => timeout_at(deadline, closed).await,
					outcome => outcome,
				};
				match outcome {
					// tolerant: a close that no peer acknowledges within the bound is the
					// peer's silence, not this teardown's failure. A peer that closed at the
					// same moment and then released its endpoint keeps our connection
					// draining until noq's close timer, and that peer learns nothing more
					// from waiting longer.
					Ok(Ok(())) | Err(_) => Ok(()),
					// The task dropped its sender without reporting the close.
					Ok(Err(_)) => Err(TaskFailure),
				}
			})
			.await
	}
}

/// Whether any datagram has reached this endpoint. iroh counts each one before
/// the QUIC stack sees it, and no handshake, dialed or accepted, completes
/// without one. Zero therefore proves that no handshake has completed here. It
/// does not prove that no peer heard a dial, because the reply may still be in
/// flight. A datagram from anyone else, such as a relay's address probe, also
/// counts, which costs only the longer wait.
fn has_received_datagram(ep: &Endpoint) -> bool {
	ep.metrics().socket.recv_datagrams.get() != 0
}
