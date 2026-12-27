//! The data-channel pump: event-handler wiring, the reader and drain tasks,
//! and the bounded inbound/outbound buffer operations they share with the
//! C-facing connection calls (ADR-0035).

use super::*;
use std::mem::MaybeUninit;

/// The crate's callbacks for one peer. The peer's data channel owns the
/// crate's connection, and the connection owns this handler, so a strong
/// reference here would close a cycle that outlives the peer and pins its
/// endpoint's runtime. An event for a peer that is gone has no recipient.
#[derive(Clone)]
pub(crate) struct PeerEvents {
	pub(crate) shared: Weak<PeerShared>,
}

#[async_trait::async_trait]
impl PeerConnectionEventHandler for PeerEvents {
	async fn on_ice_candidate(&self, event: RTCPeerConnectionIceEvent) {
		let Some(shared) = self.shared.upgrade() else {
			return;
		};
		// tolerant: a candidate the crate cannot render is one path the partner
		// never learns. The other candidates still carry the connection.
		let Ok(init) = event.candidate.to_json() else {
			return;
		};
		if init.candidate.is_empty() {
			return;
		}
		let Ok(text) = serde_json::to_string(&init) else {
			return;
		};
		let admitted = shared.local_candidates.lock().unwrap().admit(text);
		if admitted {
			shared.endpoint.signal(shared.id, EV_CANDIDATE);
		} else {
			publish_peer_failed(&shared);
		}
	}

	async fn on_connection_state_change(&self, state: RTCPeerConnectionState) {
		let Some(shared) = self.shared.upgrade() else {
			return;
		};
		shared
			.partner_reachable
			.store(state == RTCPeerConnectionState::Connected, Ordering::Relaxed);
		// This is the only terminal path for a peer that never opens a channel:
		// ICE can fail before any DataChannel close event exists. The once-only
		// publication path is unit-tested; forcing a real ICE timeout would make
		// the sidecar suite wait on network retry timers.
		match state {
			RTCPeerConnectionState::Failed => publish_peer_failed(&shared),
			RTCPeerConnectionState::Closed => publish_partner_ended(&shared),
			_ => {}
		}
	}

	async fn on_data_channel(&self, dc: Arc<dyn DataChannel>) {
		if let Some(shared) = self.shared.upgrade() {
			spawn_peer_task(&shared, install_remote_channel(shared.clone(), dc));
		}
	}
}

pub(crate) async fn install_remote_channel(shared: Arc<PeerShared>, dc: Arc<dyn DataChannel>) {
	let label = match dc.label().await {
		Ok(label) => label,
		Err(_) => {
			publish_peer_failed(&shared);
			return;
		}
	};
	if label != CHANNEL_LABEL {
		// Only the `ocapn` channel is this transport. Any other label is a
		// peer-created side channel, not a CapTP byte source.
		let _ = dc.close().await;
		return;
	}
	let claimed = {
		let mut slot = shared.dc.lock().unwrap();
		if slot.is_some() {
			false
		} else {
			*slot = Some(dc.clone());
			true
		}
	};
	if claimed {
		wire_channel(dc, &shared);
	} else {
		// A peer owns exactly one `ocapn` channel. A second one would interleave
		// bytes into the same inbound queue and compete for the one outbound writer,
		// so refuse it at the transport edge.
		let _ = dc.close().await;
	}
}

/// Wire one channel to the peer's queues and endpoint readiness surface.
/// Used for both the offerer's created channel and the answerer's received
/// one.
pub(crate) fn wire_channel(dc: Arc<dyn DataChannel>, shared: &Arc<PeerShared>) {
	spawn_peer_task(shared, pump_channel(dc.clone(), shared.clone()));
	spawn_peer_task(shared, drain_outbound(dc, shared.clone()));
}

/// Deliver the channel's events to the peer until the channel ends. After a local
/// close it keeps taking messages and discards them. A partner whose own close is
/// still draining gets its acknowledgements that way, instead of waiting on a
/// receive window nobody will empty.
pub(crate) async fn pump_channel(dc: Arc<dyn DataChannel>, shared: Arc<PeerShared>) {
	while let Some(event) = dc.poll().await {
		match event {
			DataChannelEvent::OnOpen => {
				{
					let mut gate = shared.open.lock().unwrap();
					if gate.closed {
						continue;
					}
					gate.open = true;
					gate.disarm_accept();
				}
				shared.endpoint.signal(shared.id, EV_OPEN | EV_WRITABLE);
			}
			DataChannelEvent::OnMessage(msg) => match stage_inbound(&shared, msg.data).await {
				Admission::Readable => shared.endpoint.signal(shared.id, EV_READABLE),
				Admission::Discarded => continue,
				Admission::Oversized => {
					publish_peer_failed(&shared);
					let _ = dc.close().await;
					return;
				}
			},
			DataChannelEvent::OnBufferedAmountLow | DataChannelEvent::OnBufferedAmountHigh => {}
			DataChannelEvent::OnClose | DataChannelEvent::OnClosing => {
				publish_partner_ended(&shared);
				return;
			}
			// OnError and events without a defined sidecar contract fail this peer
			// and settle its waiters instead of silently losing a lifecycle event.
			_ => {
				publish_peer_failed(&shared);
				return;
			}
		}
	}
	publish_partner_ended(&shared);
}

/// Seal admission before dropping the queue. If orderly close won, the
/// peer keeps its original ending, but endpoint release must still report
/// that the channel refused a packet the peer had already accepted.
pub(crate) fn send_failed(shared: &Arc<PeerShared>) {
	publish_peer_failed(shared);
	if !shared.open.lock().unwrap().failed {
		shared.endpoint.close_tasks.record_failure();
		shared.outbound.lock().unwrap().abandon();
		shared.outbound_sent.notify_one();
	}
}

/// Move C-admitted writes through the async WebRTC API without parking the
/// caller's reactor thread. `queued_bytes` includes each in-flight batch until
/// the send finishes, so the sidecar bound covers both queued and active send
/// storage. A closed queue admits nothing more, and this ends once it is empty.
pub(crate) async fn drain_outbound(dc: Arc<dyn DataChannel>, shared: Arc<PeerShared>) {
	loop {
		let packet = loop {
			let next = {
				let mut state = shared.outbound.lock().unwrap();
				match state.packets.pop_front() {
					None if state.closed => return,
					next => next,
				}
			};
			if let Some(packet) = next {
				break packet;
			}
			shared.outbound_ready.notified().await;
		};

		let len = packet.len();
		if dc.send(packet).await.is_err() {
			send_failed(&shared);
			return;
		}
		let (writable, sent) = {
			let mut state = shared.outbound.lock().unwrap();
			state.queued_bytes = state.queued_bytes.saturating_sub(len);
			(
				!state.closed && state.queued_bytes < OUTBOUND_BUFFER_BOUND,
				state.queued_bytes == 0,
			)
		};
		if sent {
			shared.outbound_sent.notify_one();
		}
		if writable {
			shared.endpoint.signal(shared.id, EV_WRITABLE);
		}
	}
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Admission {
	Readable,
	Discarded,
	Oversized,
}

/// The pump stops polling the channel while the whole packet cannot fit.
/// Commit under the same lock as the capacity and close checks so no packet
/// can appear after a reader has seen EOF.
pub(crate) async fn stage_inbound(shared: &PeerShared, packet: BytesMut) -> Admission {
	if packet.is_empty() {
		return Admission::Discarded;
	}
	if packet.len() > MAX_PACKET_BYTES || Inbound::charge(packet.len()) > INBOUND_BUFFER_BOUND {
		return Admission::Oversized;
	}
	loop {
		{
			let mut inbound = shared.inbound.lock().unwrap();
			if inbound.closed {
				return Admission::Discarded;
			}
			if inbound.has_room(packet.len()) {
				inbound.push(packet);
				return Admission::Readable;
			}
		}
		// notify_one retains a permit if the reader drains before we park.
		shared.drained.notified().await;
	}
}

#[derive(PartialEq, Eq)]
enum Ending {
	Orderly,
	Failed,
	AcceptExpired,
}

/// Close the peer and wake every task waiting on its queues.
/// A read answers EOF after an orderly close and `ERR` after a
/// failure. An orderly close keeps the admitted packets for `farewell` to
/// deliver. A failure drops them, since no channel is left to carry them.
/// Returns true only for the first transition, so `EV_CLOSED` is emitted once.
fn mark_peer_closed(shared: &PeerShared, ending: Ending) -> bool {
	let (first, terminal_failed) = {
		let mut state = shared.open.lock().unwrap();
		if ending == Ending::AcceptExpired && (state.open || state.closed) {
			return false;
		}
		let first = !state.closed;
		if first {
			state.closed = true;
			state.disarm_accept();
			state.failed = ending != Ending::Orderly;
		}
		(first, state.failed)
	};
	{
		let mut state = shared.inbound.lock().unwrap();
		state.failed = terminal_failed;
		state.closed = true;
	}
	shared.drained.notify_waiters();
	shared.drained.notify_one();
	{
		let mut outbound = shared.outbound.lock().unwrap();
		outbound.closed = true;
		if terminal_failed {
			outbound.abandon();
		}
	}
	shared.outbound_ready.notify_waiters();
	shared.outbound_ready.notify_one();
	first
}

/// Publish the peer's terminal readiness for a close its own holder made, by
/// explicit close or handle release. `OpenGate.closed` owns once-only
/// publication across this, `publish_partner_ended` and `publish_peer_failed`.
/// `EV_CLOSED` alone tells the holder its connection has retired.
pub(crate) fn publish_peer_closed(shared: &PeerShared) {
	if mark_peer_closed(shared, Ending::Orderly) {
		shared.endpoint.signal(shared.id, EV_CLOSED);
	}
}

/// Publish that the channel ended in order with nothing local having closed
/// it. `EV_READABLE` with `EV_CLOSED` tells the holder to read the packets that
/// arrived first, and the read after them answers end of stream. `EV_CLOSED`
/// alone would report a lost connection and discard a partner's last packets.
pub(crate) fn publish_partner_ended(shared: &PeerShared) {
	if mark_peer_closed(shared, Ending::Orderly) {
		shared.endpoint.signal(shared.id, EV_READABLE | EV_CLOSED);
	}
}

/// The managed listener owns the deadline. Manual signaling has no
/// corresponding exchange, so only the driver receives this record.
pub(crate) fn expire_accept(shared: &Arc<PeerShared>) {
	if mark_peer_closed(shared, Ending::AcceptExpired) {
		shared.endpoint.driver_readiness.signal(shared.id, EV_ACCEPT_EXPIRED);
		close_shared_async(shared);
	}
}

pub(crate) fn publish_peer_failed(shared: &Arc<PeerShared>) {
	if mark_peer_closed(shared, Ending::Failed) {
		shared.endpoint.signal(shared.id, EV_CLOSED);
		close_shared_async(shared);
	}
}

/// Copy exactly one inbound packet. A too-small destination leaves the packet
/// queued for retry, because splitting it would change the DataChannel message
/// boundary the Host profile relies on.
pub(crate) fn take_inbound_packet(state: &mut Inbound, dest: &mut [MaybeUninit<u8>]) -> isize {
	let packet = match state.packets.front() {
		Some(packet) => packet,
		None => return 0,
	};
	if packet.len() > dest.len() {
		return BUFFER_TOO_SMALL as isize;
	}
	let packet = state.packets.pop_front().unwrap();
	dest[..packet.len()].write_copy_of_slice(&packet);
	state.charged_bytes = state.charged_bytes.saturating_sub(Inbound::charge(packet.len()));
	packet.len() as isize
}

pub(crate) fn terminal_read_result(state: &Inbound) -> isize {
	if state.failed {
		ERR as isize
	} else if state.closed {
		0
	} else {
		WOULD_BLOCK as isize
	}
}

/// What the gate says of the channel: `OK` once open, `WOULD_BLOCK` while it
/// is still being established, `CLOSED` after a clean close, `ERR` after a
/// failure.
pub(crate) fn open_result(gate: &OpenGate) -> i32 {
	if gate.closed {
		return if gate.failed { ERR } else { CLOSED };
	}
	if gate.open { OK } else { WOULD_BLOCK }
}

/// Admit one whole packet to an open channel's send queue, or say why not.
/// `WOULD_BLOCK` covers a channel still opening and a full queue. An ended
/// channel answers with its ending, `CLOSED` or `ERR`. The gate latches that
/// ending before the queue closes, so a queue found closed reads the gate.
pub(crate) fn try_send(shared: &PeerShared, bytes: &[u8]) -> isize {
	match open_result(&shared.open.lock().unwrap()) {
		OK => {}
		pending_or_ended => return pending_or_ended as isize,
	}
	if bytes.is_empty() {
		return 0;
	}
	if shared.dc.lock().unwrap().is_none() {
		return WOULD_BLOCK as isize;
	}
	let accepted = enqueue_outbound(&mut shared.outbound.lock().unwrap(), bytes);
	if accepted > 0 {
		shared.outbound_ready.notify_one();
	}
	if accepted == ERR as isize {
		// The queue closed between the two locks, so the gate holds the ending.
		return match open_result(&shared.open.lock().unwrap()) {
			CLOSED => CLOSED as isize,
			_ => ERR as isize,
		};
	}
	accepted
}

/// Admit one whole packet. A prefix would become a distinct DataChannel message,
/// so a packet either enters complete or the caller retries it unchanged.
pub(crate) fn enqueue_outbound(state: &mut Outbound, bytes: &[u8]) -> isize {
	if state.closed {
		return ERR as isize;
	}
	if bytes.is_empty() {
		return 0;
	}
	if bytes.len() > MAX_PACKET_BYTES {
		return BUFFER_TOO_SMALL as isize;
	}
	let room = OUTBOUND_BUFFER_BOUND.saturating_sub(state.queued_bytes);
	if room < bytes.len() {
		return WOULD_BLOCK as isize;
	}
	state.packets.push_back(BytesMut::from(bytes));
	state.queued_bytes += bytes.len();
	bytes.len() as isize
}
