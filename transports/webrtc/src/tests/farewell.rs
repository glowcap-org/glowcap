//! Closing a connected peer: its partner receives every admitted packet before
//! the end of the channel, and endpoint release reports the packets it does not.

use super::*;
use std::time::Instant;

/// How long a test waits for a step that is certain to come.
const STEP_DEADLINE: Duration = Duration::from_secs(10);

/// One endpoint with one peer, in either signaling role.
struct Side {
	endpoint: *mut GlowcapWebrtcEndpoint,
	peer: *mut GlowcapWebrtcPeer,
}

impl Side {
	fn new(is_offerer: i32) -> Self {
		let config = GlowcapWebrtcEndpointConfig {
			ice_servers: std::ptr::null(),
			ice_server_count: 0,
			include_loopback_candidates: 1,
			worker_threads: 0,
		};
		let endpoint = test_endpoint_new(&config);
		assert!(!endpoint.is_null());
		// SAFETY: `endpoint` is the live handle just created, which this side frees after its peer.
		let peer = unsafe { glowcap_webrtc_sidecar_peer_new(endpoint, is_offerer) };
		assert!(!peer.is_null());
		Self { endpoint, peer }
	}

	fn shared(&self) -> &PeerShared {
		// SAFETY: `peer` stays live until `free` consumes this side.
		unsafe { &(*self.peer).shared }
	}

	/// Run one signaling call that writes text.
	fn text(
		&self,
		call: unsafe extern "C" fn(*mut GlowcapWebrtcPeer, *mut u8, usize, *mut usize) -> i32,
	) -> Option<Vec<u8>> {
		let mut out = vec![0u8; MAX_SIGNAL_BYTES];
		let mut len = 0usize;
		// SAFETY: the peer is live, and `out` and `len` are writable locals of the sizes passed.
		let status = unsafe { call(self.peer, out.as_mut_ptr(), out.len(), &mut len) };
		if status == WOULD_BLOCK {
			return None;
		}
		assert_eq!(status, OK);
		out.truncate(len);
		Some(out)
	}

	fn set_remote(&self, sdp: &[u8], is_offer: i32) {
		// SAFETY: the peer is live, and `sdp` is a live slice of the length passed.
		let status = unsafe { glowcap_webrtc_sidecar_peer_set_remote(self.peer, sdp.as_ptr(), sdp.len(), is_offer) };
		assert_eq!(status, OK);
	}

	fn carry_candidates_to(&self, far: &Side) {
		while let Some(text) = self.text(glowcap_webrtc_sidecar_peer_next_local_candidate) {
			// SAFETY: the far peer is live, and `text` is a live buffer of the length passed.
			let status =
				unsafe { glowcap_webrtc_sidecar_peer_add_remote_candidate(far.peer, text.as_ptr(), text.len()) };
			assert_eq!(status, OK);
		}
	}

	fn is_open(&self) -> bool {
		// SAFETY: the peer is live.
		unsafe { glowcap_webrtc_sidecar_peer_is_open(self.peer) == OK }
	}

	fn try_send(&self, packet: &[u8]) -> isize {
		// SAFETY: the peer is live, and `packet` is a live slice of the length passed.
		unsafe { glowcap_webrtc_sidecar_conn_try_send_packet(self.peer, packet.as_ptr(), packet.len()) }
	}

	fn send(&self, packet: &[u8]) {
		assert_eq!(self.try_send(packet), packet.len() as isize);
	}

	/// The next packet, or the status that says why there is none.
	fn receive(&self) -> Result<Vec<u8>, isize> {
		let mut buf = vec![0u8; MAX_PACKET_BYTES];
		// SAFETY: the peer is live, and `buf` is a writable buffer of the length passed.
		let n = unsafe { glowcap_webrtc_sidecar_conn_try_receive_packet(self.peer, buf.as_mut_ptr(), buf.len()) };
		if n <= 0 {
			return Err(n);
		}
		buf.truncate(n as usize);
		Ok(buf)
	}

	/// Every packet up to the end of the channel, and the status that ended it.
	fn receive_to_end(&self) -> (Vec<Vec<u8>>, isize) {
		let deadline = Instant::now() + STEP_DEADLINE;
		let mut packets = Vec::new();
		loop {
			match self.receive() {
				Ok(packet) => packets.push(packet),
				Err(status) if status == WOULD_BLOCK as isize => {
					assert!(Instant::now() < deadline, "the partner never saw the channel end");
					std::thread::sleep(Duration::from_millis(1));
				}
				Err(status) => return (packets, status),
			}
		}
	}

	fn close_peer(&self) {
		// SAFETY: the peer is live, and closing leaves it live.
		unsafe { glowcap_webrtc_sidecar_conn_close(self.peer) };
	}

	/// Free the peer, then the endpoint, and answer the endpoint's result.
	fn free(self) -> i32 {
		// SAFETY: this side owns both handles, and consuming it frees each once, the peer first.
		unsafe {
			glowcap_webrtc_sidecar_peer_free(self.peer);
			glowcap_webrtc_sidecar_endpoint_free(self.endpoint)
		}
	}
}

/// Signal two peers on their own endpoints until `done` holds for them.
fn signal_until(done: impl Fn(&Side, &Side) -> bool, prepare: impl FnOnce(&Side, &Side)) -> (Side, Side) {
	let offerer = Side::new(1);
	let answerer = Side::new(0);
	prepare(&offerer, &answerer);
	let offer = offerer.text(glowcap_webrtc_sidecar_peer_create_offer).unwrap();
	answerer.set_remote(&offer, 1);
	let answer = answerer.text(glowcap_webrtc_sidecar_peer_create_answer).unwrap();
	offerer.set_remote(&answer, 0);
	let deadline = Instant::now() + STEP_DEADLINE;
	while !done(&offerer, &answerer) {
		assert!(Instant::now() < deadline, "the loopback channel never opened");
		offerer.carry_candidates_to(&answerer);
		answerer.carry_candidates_to(&offerer);
		std::thread::sleep(Duration::from_millis(2));
	}
	(offerer, answerer)
}

/// Two peers with an open channel between them.
fn connected() -> (Side, Side) {
	signal_until(|offerer, answerer| offerer.is_open() && answerer.is_open(), |_, _| {})
}

fn numbered_packets(count: usize, len: usize) -> Vec<Vec<u8>> {
	(0..count)
		.map(|i| {
			let mut packet = vec![i as u8; len];
			packet[..4].copy_from_slice(&(i as u32).to_be_bytes());
			packet
		})
		.collect()
}

#[test]
fn closing_a_peer_delivers_every_admitted_packet_in_order() {
	let packets = numbered_packets(48, 4096);
	for round in 0..4 {
		let (sender, receiver) = connected();
		for packet in &packets {
			sender.send(packet);
		}
		sender.close_peer();
		let (received, _) = receiver.receive_to_end();
		assert_eq!(received.len(), packets.len(), "round {round}: close discarded packets");
		assert!(received == packets, "round {round}: packets arrived out of order");
		assert_eq!(sender.free(), OK, "round {round}");
		assert_eq!(receiver.free(), OK, "round {round}");
	}
}

/// Freeing the peer is the same close, and endpoint release waits for it.
#[test]
fn freeing_a_peer_delivers_every_admitted_packet() {
	let packets = numbered_packets(8, 1024);
	let (sender, receiver) = connected();
	for packet in &packets {
		sender.send(packet);
	}
	assert_eq!(sender.free(), OK);
	assert!(receiver.receive_to_end().0 == packets, "release discarded packets");
	assert_eq!(receiver.free(), OK);
}

/// Two peers that close at once with full queues neither wait for each other's
/// reader nor report a failure.
#[test]
fn crossing_closes_finish_without_a_reader() {
	let packet = vec![7u8; MAX_PACKET_BYTES];
	let (offerer, answerer) = connected();
	// The queue admits this much at once even when nothing leaves it.
	for _ in 0..OUTBOUND_BUFFER_BOUND / MAX_PACKET_BYTES {
		offerer.send(&packet);
		answerer.send(&packet);
	}
	let began = Instant::now();
	offerer.close_peer();
	answerer.close_peer();
	assert_eq!(offerer.free(), OK);
	assert_eq!(answerer.free(), OK);
	assert!(
		began.elapsed() < Duration::from_secs(5),
		"crossing closes waited for each other"
	);
}

/// A connected partner that stops reading holds back packets past the drain
/// bound. The close still ends, and endpoint release reports what it dropped.
#[test]
fn packets_a_connected_partner_never_takes_fail_the_release() {
	/// Longer than two SCTP retransmission timeouts, so a lost datagram is not
	/// mistaken for a full partner.
	const QUIET: Duration = Duration::from_millis(3_500);

	let packet = vec![7u8; MAX_PACKET_BYTES];
	let (sender, receiver) = connected();
	let mut refused_since = Instant::now();
	while refused_since.elapsed() < QUIET {
		if sender.try_send(&packet) > 0 {
			refused_since = Instant::now();
		} else {
			std::thread::sleep(Duration::from_millis(5));
		}
	}
	assert_eq!(sender.free(), ERR);
	assert_eq!(receiver.free(), OK);
}

/// A partner that vanishes leaves its last packet unacknowledged. The close ends
/// at the drain bound, and that departure is no failure of the endpoint.
#[test]
fn a_vanished_partner_does_not_fail_the_release() {
	let (sender, receiver) = connected();
	// Occupy every worker of the partner's runtime past the drain bound, so its
	// connection answers nothing.
	for _ in 0..WORKER_THREADS {
		receiver
			.shared()
			.endpoint
			.runtime()
			.handle()
			.spawn(async { std::thread::sleep(CLOSE_DRAIN_TIMEOUT + Duration::from_secs(1)) });
	}
	std::thread::sleep(Duration::from_millis(100));
	sender.send(b"last");
	assert_eq!(sender.free(), OK);
	assert_eq!(receiver.free(), OK);
}

/// A task that panics while it installs the partner's channel fails the release,
/// as every other task of a peer does.
#[test]
fn a_panicking_channel_task_fails_the_release() {
	let (offerer, answerer) = signal_until(
		|offerer, _| offerer.is_open(),
		|_, answerer| {
			let shared = answerer.shared();
			let poisoned = catch_unwind(AssertUnwindSafe(|| {
				let _slot = shared.dc.lock().unwrap();
				panic!("poison the channel slot");
			}));
			assert!(poisoned.is_err());
		},
	);
	// The answerer's channel callback has no observable effect after the panic,
	// so give it time to run.
	std::thread::sleep(Duration::from_millis(200));
	assert_eq!(answerer.free(), ERR);
	assert_eq!(offerer.free(), OK);
}
