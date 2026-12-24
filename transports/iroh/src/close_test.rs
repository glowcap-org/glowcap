//! Endpoint release and the one close it waits for: a peer that completed a
//! handshake gets the whole drain, and a dial nobody answered gets the short
//! bound.

use crate::close::SILENT_CLOSE_TIMEOUT;
use crate::connect_test::black_hole_target;
use crate::tests::{close_endpoint, direct_endpoint, free_endpoint, glowcap_iroh_sidecar_endpoint_start_connect};
use crate::{ALPN, DIAL_OK, GlowcapIrohEndpoint, dialable_addrs, tls_provider};
use iroh::endpoint::{ConnectionError, presets};
use iroh::{Endpoint, EndpointAddr};
use std::net::{SocketAddr, UdpSocket};
use std::time::{Duration, Instant};

/// Long enough for a started close to be under way, and shorter than any drain
/// these tests wait for.
const CLOSE_UNDER_WAY: Duration = Duration::from_millis(20);

/// Between the short bound and the three seconds QUIC drains a connection that
/// has no measured round trip.
const SHORT_RELEASE: Duration = Duration::from_secs(1);

/// The peer runs on a current-thread runtime that advances only inside
/// `block_on`, so between calls it acknowledges nothing and the drain stays
/// owed. iroh marks the endpoint closed at the very end of its close, which a
/// clone of the endpoint shows after the release.
#[test]
fn release_waits_for_a_close_already_in_progress_to_reach_its_peer() {
	/// A slow first round trip, so QUIC's drain is far longer than the short bound.
	const FIRST_ROUND_TRIP: Duration = Duration::from_millis(200);

	let client = direct_endpoint(5_000);
	let peer_rt = tokio::runtime::Builder::new_current_thread()
		.enable_all()
		.build()
		.unwrap();
	let peer = peer_rt
		.block_on(
			Endpoint::builder(presets::Minimal)
				.crypto_provider(tls_provider())
				.alpns(vec![ALPN.to_vec()])
				.bind(),
		)
		.unwrap();
	let mut addr = EndpointAddr::new(peer.id());
	for sock in dialable_addrs(&peer) {
		addr = addr.with_ip_addr(sock);
	}
	let dialer = client.ep.clone();
	let dial = client.rt.spawn(async move { dialer.connect(addr, ALPN).await });
	std::thread::sleep(FIRST_ROUND_TRIP);
	let accepted = peer_rt.block_on(async { peer.accept().await.unwrap().await.unwrap() });
	let dialed = client.rt.block_on(dial).unwrap().unwrap();

	dialed.close(0u32.into(), b"");
	drop(dialed);
	let observer = client.ep.clone();
	close_endpoint(&client);
	std::thread::sleep(CLOSE_UNDER_WAY);
	assert!(
		!observer.is_closed(),
		"the peer acknowledged nothing, so the drain is owed"
	);

	let started = Instant::now();
	assert_eq!(free_endpoint(client), 0);
	assert!(observer.is_closed(), "release returned before the close finished");
	assert!(
		started.elapsed() > SILENT_CLOSE_TIMEOUT,
		"the drain was too short to tell the two bounds apart"
	);

	let reason = peer_rt.block_on(async {
		tokio::time::timeout(Duration::from_secs(5), accepted.closed())
			.await
			.expect("the peer observes the close")
	});
	assert!(matches!(reason, ConnectionError::ApplicationClosed(_)), "{reason:?}");
	drop(accepted);
	peer_rt.block_on(peer.close());
}

/// An endpoint with one dial in flight to a bound port that never answers, the
/// port, and the address the dial's first datagram came from.
fn dial_silent_port() -> (Box<GlowcapIrohEndpoint>, UdpSocket, SocketAddr) {
	let (socket, id, hint) = black_hole_target();
	socket.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
	let endpoint = direct_endpoint(30_000);
	assert_eq!(
		glowcap_iroh_sidecar_endpoint_start_connect(&endpoint, 1, id.as_ptr(), id.len(), hint.as_ptr(), hint.len()),
		DIAL_OK
	);
	let (_, from) = socket
		.recv_from(&mut [0u8; 2048])
		.expect("the dial sends its first datagram");
	(endpoint, socket, from)
}

/// Close then release at once races the two calls, a pause between them lets
/// the close start first, and a release alone starts its own.
#[test]
fn release_does_not_drain_a_dial_nobody_answered() {
	for (close_first, pause, rounds) in [
		(true, Duration::ZERO, 20),
		(true, CLOSE_UNDER_WAY, 5),
		(false, Duration::ZERO, 5),
	] {
		for round in 0..rounds {
			let (endpoint, _socket, _) = dial_silent_port();
			if close_first {
				close_endpoint(&endpoint);
			}
			std::thread::sleep(pause);
			let started = Instant::now();
			assert_eq!(free_endpoint(endpoint), 0);
			let elapsed = started.elapsed();
			assert!(
				elapsed < SHORT_RELEASE,
				"round {round}, close first {close_first}, pause {pause:?}: release took {elapsed:?}"
			);
		}
	}
}

/// One datagram back is enough to mean a peer may be there, whatever it says.
#[test]
fn release_drains_a_dial_that_heard_an_answer() {
	let (endpoint, socket, from) = dial_silent_port();
	let observer = endpoint.ep.clone();
	close_endpoint(&endpoint);
	socket.send_to(b"answer", from).unwrap();
	std::thread::sleep(CLOSE_UNDER_WAY);
	assert_eq!(free_endpoint(endpoint), 0);
	assert!(observer.is_closed(), "release returned before the close finished");
}
