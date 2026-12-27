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
	let rt = tokio::runtime::Builder::new_multi_thread()
		.worker_threads(1)
		.enable_all()
		.build()
		.unwrap();
	let runtime = RuntimeOwner::new(rt);
	let (held, released) = mpsc::channel();
	let building = peer_connection::spawn_build(
		&runtime,
		Arc::new(Held(held)),
		&[],
		true,
		SCTP_RECEIVE_BUFFER_BOUND,
		OUTBOUND_BUFFER_BOUND,
	)
	.unwrap();
	peer_connection::close_when_built(&runtime, building);
	assert_eq!(
		released.recv_timeout(Duration::from_secs(10)),
		Err(mpsc::RecvTimeoutError::Disconnected),
		"the late connection is still running"
	);
}
