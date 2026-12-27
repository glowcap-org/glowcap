//! A peer build that outlives its caller: the connection the library still
//! finishes building is closed, which stops its driver.

use super::*;
use std::sync::mpsc;
use webrtc::peer_connection::PeerConnectionEventHandler;

/// The library holds its handler for as long as the connection's driver runs,
/// so this sender going away is the driver having stopped.
struct Held(#[allow(dead_code)] mpsc::Sender<()>);

impl PeerConnectionEventHandler for Held {}

#[test]
fn a_build_nobody_waits_for_is_closed_when_it_finishes() {
	let shared = test_shared(1);
	let endpoint = &shared.endpoint;
	let runtime = endpoint.runtime();
	let (held, released) = mpsc::channel();
	let other_builds = u32::try_from(constants_gen::MAX_PEER_BUILDS - 1).unwrap();
	let _others = endpoint.build_slots.try_acquire_many(other_builds).unwrap();
	let slot = endpoint.build_slots.clone().try_acquire_owned().unwrap();
	let building = peer_connection::spawn_build(
		runtime,
		Arc::new(Held(held)),
		&[],
		true,
		SCTP_RECEIVE_BUFFER_BOUND,
		OUTBOUND_BUFFER_BOUND,
	)
	.unwrap();
	// Establish that the library actually built the peer. Hold delivery of
	// that handle until the caller has timed out and transferred ownership.
	let built = runtime.block_on(building).unwrap().expect("build the peer");
	let (send, receive) = tokio::sync::oneshot::channel();
	let delayed = runtime.spawn(async move {
		receive.await.unwrap();
		Some(built)
	});
	assert!(matches!(
		peer_connection::join_build(endpoint, slot, delayed, Duration::ZERO),
		Err(peer_connection::BuildError::TimedOut)
	));
	let mut handle = GlowcapWebrtcEndpoint {
		inner: endpoint.clone(),
	};
	let mut peer = std::ptr::dangling_mut();
	// SAFETY: the endpoint and output are live, and the held slots prevent a new peer.
	let status = unsafe { glowcap_webrtc_sidecar_peer_create(&mut handle, 1, &mut peer) };
	assert_eq!(status, WOULD_BLOCK);
	assert!(peer.is_null());
	send.send(()).unwrap();
	assert!(endpoint.close_tasks.wait().is_ok());
	assert_eq!(endpoint.build_slots.available_permits(), 1);
	assert_eq!(
		released.recv_timeout(Duration::from_secs(10)),
		Err(mpsc::RecvTimeoutError::Disconnected),
		"the late connection is still running"
	);
}
