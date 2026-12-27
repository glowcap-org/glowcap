//! Far candidates that arrive before the remote description: one the
//! connection refuses costs that one path and nothing else.

use super::*;
use std::time::Instant;
use webrtc::peer_connection::{RTCStatsReportEntry, StatsSelector};

fn add_candidate(side: &Side, ice: &[u8]) -> i32 {
	// SAFETY: the side owns a live handle, and `ice` is a live slice of the length passed.
	unsafe { glowcap_webrtc_sidecar_peer_add_remote_candidate(side.peer.as_ptr(), ice.as_ptr(), ice.len()) }
}

#[test]
fn a_refused_early_candidate_does_not_discard_the_next_candidate() {
	let offerer = Side::new(1, 1);
	let answerer = Side::new(0, 1);
	let mut offer = vec![0u8; MAX_SIGNAL_BYTES];
	let mut len = 0usize;
	// SAFETY: the peer is live, and `offer` and `len` are writable locals of the sizes passed.
	let status = unsafe {
		glowcap_webrtc_sidecar_peer_create_offer(offerer.peer.as_ptr(), offer.as_mut_ptr(), offer.len(), &mut len)
	};
	assert_eq!(status, OK);

	let refused = br#"{"candidate":"candidate:not a candidate"}"#;
	let usable = br#"{"candidate":"candidate:1 1 udp 100 127.0.0.1 9000 typ host"}"#;
	assert_eq!(add_candidate(&answerer, refused), OK);
	assert_eq!(add_candidate(&answerer, usable), OK);
	// SAFETY: the peer is live, and `offer` holds `len` initialized bytes.
	let status = unsafe { glowcap_webrtc_sidecar_peer_set_remote(answerer.peer.as_ptr(), offer.as_ptr(), len, 1) };
	assert_eq!(status, OK, "a refused early candidate failed the description");

	// The usable candidate was only supplied before the description. Its
	// presence in the actual connection proves the queued candidate was added.
	// SAFETY: the answerer owns the live peer until `free` below.
	let peer = unsafe { answerer.peer.as_ref() };
	let stats = peer
		.shared
		.endpoint
		.runtime()
		.block_on_within(
			Duration::from_secs(5),
			peer.pc.get_stats(Instant::now(), StatsSelector::None),
		)
		.expect("read ICE candidate stats");
	let replayed = stats
		.iter()
		.any(|entry| matches!(entry, RTCStatsReportEntry::RemoteCandidate(candidate) if candidate.port == 9000));
	assert!(replayed, "the usable early candidate was never applied");

	// The same text after the description is refused on its own call.
	assert_eq!(add_candidate(&answerer, refused), ERR);

	assert_eq!(answerer.free(), OK);
	assert_eq!(offerer.free(), OK);
}
