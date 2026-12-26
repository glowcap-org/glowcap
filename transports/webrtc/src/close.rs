//! Teardown of one peer: the tasks a peer runs, the farewell that delivers its
//! admitted packets, and the crate-level close, all reported to endpoint release.

use super::*;
use std::future::Future;
use std::time::Duration;
use tokio::time::Instant;

/// Maximum time the crate may retain one peer after glowcap has committed its
/// local close, delivery of its last packets included. It must not make the
/// endpoint's final release barrier unbounded. Fifteen seconds matches the
/// transport-level dead-peer bound used by the iroh sidecar and is ample for
/// SCTP/DTLS shutdown without licensing a stuck task.
pub(crate) const PEER_CLOSE_TIMEOUT: Duration = Duration::from_secs(15);

/// The part of `PEER_CLOSE_TIMEOUT` a closing peer may spend delivering the
/// packets it admitted. The rest is left for the crate's own teardown.
pub(crate) const CLOSE_DRAIN_TIMEOUT: Duration = Duration::from_secs(10);

/// How often a closing peer asks whether its partner has acknowledged the last
/// bytes. The crate has no event for it that the closing peer could await.
const ACKNOWLEDGEMENT_POLL: Duration = Duration::from_millis(5);

impl Outbound {
	/// Drop the packets no channel is left to carry.
	pub(crate) fn abandon(&mut self) {
		self.packets.clear();
		self.queued_bytes = 0;
	}
}

/// Run one of a peer's channel tasks under the endpoint's barrier. The task ends
/// with its work or once the peer's close has finished, whichever is first, so a
/// crate future that never resolves cannot hold endpoint release. A panic leaves
/// the permit unfinished and fails that release.
pub(crate) fn spawn_peer_task(shared: &PeerShared, work: impl Future<Output = ()> + Send + 'static) {
	let permit = shared.endpoint.close_tasks.acquire();
	let mut retired = shared.retired.subscribe();
	shared.endpoint.runtime().handle().spawn(async move {
		// The select drops `work`, and with it the task's hold on the peer,
		// before the permit reports the task finished.
		tokio::select! {
			() = work => {}
			_ = retired.wait_for(|retired| *retired) => {}
		}
		permit.succeed();
	});
}

/// Ends a peer's channel tasks when its close is over, a panicking close
/// included.
struct Retire(Arc<PeerShared>);

impl Drop for Retire {
	fn drop(&mut self) {
		self.0.retired.send_replace(true);
	}
}

/// Start the crate-level close without waiting on the caller's thread. Terminal
/// state and readiness are published before this runs, so no packet is admitted
/// after it. The task delivers the packets admitted earlier, then closes the
/// connection, and fails endpoint release when either misses its bound. It owns
/// an `Arc` to the connection until that finishes.
pub(crate) fn close_shared_async(shared: &Arc<PeerShared>) {
	let pc = shared.pc.lock().unwrap().as_ref().and_then(|pc| pc.upgrade());
	let Some(pc) = pc else {
		return;
	};
	if shared.close_started.swap(true, Ordering::AcqRel) {
		return;
	}
	let permit = shared.endpoint.close_tasks.acquire();
	let peer = Retire(shared.clone());
	shared.endpoint.runtime().handle().spawn(async move {
		let began = Instant::now();
		let delivered = farewell(&peer.0, began + CLOSE_DRAIN_TIMEOUT).await;
		let closed = tokio::time::timeout_at(began + PEER_CLOSE_TIMEOUT, pc.close()).await;
		drop((peer, pc));
		if delivered.is_ok() && closed.is_ok_and(|result| result.is_ok()) {
			permit.succeed();
		}
	});
}

/// The close ended with admitted packets the partner may not have.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Undelivered;

/// Wait until `deadline` for the partner to have every packet this peer admitted:
/// first for `drain_outbound` to hand the queue to SCTP, then for the partner to
/// acknowledge those bytes, because closing the connection discards whatever is
/// still in flight. A channel that failed or never opened has nothing to wait for.
///
/// Fails when, at the deadline, packets are still queued or a partner that is
/// still connected has not acknowledged them.
pub(crate) async fn farewell(shared: &PeerShared, deadline: Instant) -> Result<(), Undelivered> {
	{
		let gate = shared.open.lock().unwrap();
		if !gate.open || gate.failed {
			return Ok(());
		}
	}
	let sent = async {
		while shared.outbound.lock().unwrap().queued_bytes != 0 {
			shared.outbound_sent.notified().await;
		}
	};
	tokio::time::timeout_at(deadline, sent).await.map_err(|_| Undelivered)?;

	let channel = shared.dc.lock().unwrap().clone();
	let Some(channel) = channel else {
		return Ok(());
	};
	let acknowledged = async {
		// The crate forgets a channel its partner closed and answers an error, so
		// a partner that left first ends this wait.
		while channel.outstanding_bytes().await.is_ok_and(|bytes| bytes != 0) {
			tokio::time::sleep(ACKNOWLEDGEMENT_POLL).await;
		}
	};
	let expired = tokio::time::timeout_at(deadline, acknowledged).await.is_err();
	// tolerant: a partner ICE no longer reaches may lose bytes SCTP already sent.
	// That is the partner's departure, which must not fail the release of an
	// endpoint its other peers share.
	if expired && shared.partner_reachable.load(Ordering::Relaxed) {
		return Err(Undelivered);
	}
	Ok(())
}
