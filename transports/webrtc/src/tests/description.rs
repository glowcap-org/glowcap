//! A local description that does not fit the caller's buffer: the call reports
//! the length it needs and leaves the peer able to answer the retry.

use super::*;

type Describe = unsafe extern "C" fn(*mut GlowcapWebrtcPeer, *mut u8, usize, *mut usize) -> i32;

/// Ask with a buffer one byte short of the reported length, then with that length.
fn described_on_retry(side: &Side, call: Describe) -> Vec<u8> {
	let mut required = 0usize;
	// SAFETY: the peer is live, a null buffer of zero capacity is within the contract, and `required` is a local.
	let status = unsafe { call(side.peer.as_ptr(), std::ptr::null_mut(), 0, &mut required) };
	assert_eq!(status, BUFFER_TOO_SMALL);
	assert!(required > 0 && required <= MAX_SIGNAL_BYTES);

	let mut out = vec![0u8; required];
	let mut len = 0usize;
	// SAFETY: the peer is live, and `out` and `len` are writable locals of the sizes passed.
	let status = unsafe { call(side.peer.as_ptr(), out.as_mut_ptr(), out.len(), &mut len) };
	assert_eq!(status, OK, "the retry the first call asked for was refused");
	out.truncate(len);
	out
}

#[test]
fn a_description_too_long_for_the_buffer_is_produced_on_retry() {
	let offerer = Side::new(1, 1);
	let answerer = Side::new(0, 1);

	let offer = described_on_retry(&offerer, glowcap_webrtc_sidecar_peer_create_offer);
	// SAFETY: the peer is live, and `offer` is a live slice of the length passed.
	let status =
		unsafe { glowcap_webrtc_sidecar_peer_set_remote(answerer.peer.as_ptr(), offer.as_ptr(), offer.len(), 1) };
	assert_eq!(status, OK);
	let answer = described_on_retry(&answerer, glowcap_webrtc_sidecar_peer_create_answer);
	// SAFETY: as above, for the offerer and `answer`.
	let status =
		unsafe { glowcap_webrtc_sidecar_peer_set_remote(offerer.peer.as_ptr(), answer.as_ptr(), answer.len(), 0) };
	assert_eq!(status, OK);

	assert_eq!(answerer.free(), OK);
	assert_eq!(offerer.free(), OK);
}
