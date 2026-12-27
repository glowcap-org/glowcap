//! Endpoint release and the one close it waits for: a peer that completed a
//! handshake gets the whole drain, and a dial nobody answered gets the short
//! bound.

use crate::close::SILENT_CLOSE_TIMEOUT;
use crate::connect_test::black_hole_target;
use crate::ffi_handles::drain_records;
use crate::tests::{
	close_endpoint, direct_endpoint, free_endpoint, glowcap_iroh_sidecar_endpoint_start_connect, shutdown_endpoint,
};
use crate::{ALPN, DIAL_OK, EV_ACCEPT, EV_SHUTDOWN, GlowcapIrohEndpoint, WOULD_BLOCK, dialable_addrs, tls_provider};
use iroh::endpoint::{ConnectionError, presets};
use iroh::{Endpoint, EndpointAddr};
use std::net::{SocketAddr, UdpSocket};
use std::time::{Duration, Instant};

/// How long a test waits for a step that is certain to come.
const STEP_DEADLINE: Duration = Duration::from_secs(10);

/// Block until the endpoint's close has started. iroh resolves `closed` at the
/// start of a close and sets `is_closed` at its end.
fn wait_for_close_start(endpoint: &GlowcapIrohEndpoint) {
	let started = endpoint.ep.closed();
	endpoint
		.rt
		.block_on(async { tokio::time::timeout(STEP_DEADLINE, started).await })
		.expect("the close starts");
}

/// Block until the endpoint has handed its first bytes to a socket.
fn wait_for_first_send(ep: &Endpoint) {
	let deadline = Instant::now() + STEP_DEADLINE;
	while ep.metrics().socket.send_ipv4.get() + ep.metrics().socket.send_ipv6.get() == 0 {
		assert!(Instant::now() < deadline, "the dial sends its first datagram");
		std::thread::sleep(Duration::from_millis(1));
	}
}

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
	wait_for_first_send(&client.ep);
	std::thread::sleep(FIRST_ROUND_TRIP);
	let accepted = peer_rt.block_on(async { peer.accept().await.unwrap().await.unwrap() });
	let dialed = client.rt.block_on(dial).unwrap().unwrap();

	dialed.close(0u32.into(), b"");
	drop(dialed);
	let observer = client.ep.clone();
	close_endpoint(&client);
	wait_for_close_start(&client);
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

/// Release takes the short wait whether it joins a close that
/// `endpoint_close` started or starts its own. It waits out the short bound, and
/// returns while iroh's drain is still running.
#[test]
fn release_takes_the_short_wait_for_an_unanswered_dial_in_each_call_order() {
	for close_first in [true, false] {
		let (endpoint, _socket, _) = dial_silent_port();
		let observer = endpoint.ep.clone();
		if close_first {
			close_endpoint(&endpoint);
			wait_for_close_start(&endpoint);
		}
		let started = Instant::now();
		assert_eq!(free_endpoint(endpoint), 0);
		assert!(
			started.elapsed() >= SILENT_CLOSE_TIMEOUT,
			"close first {close_first}: release did not wait for the close"
		);
		assert!(
			!observer.is_closed(),
			"close first {close_first}: release waited for the whole drain"
		);
	}
}

/// Block until the endpoint's one shutdown record has been drained.
fn wait_for_shutdown_record(endpoint: &GlowcapIrohEndpoint) {
	let readiness = endpoint.readiness.get().expect("shutdown creates the channel");
	let deadline = Instant::now() + STEP_DEADLINE;
	loop {
		assert!(Instant::now() < deadline, "shutdown reports");
		let reports = drain_records(readiness, 8)
			.iter()
			.filter(|event| event.subject == 0 && event.events == EV_SHUTDOWN)
			.count();
		if reports != 0 {
			assert_eq!(reports, 1);
			return;
		}
		std::thread::sleep(Duration::from_millis(1));
	}
}

/// The close would cut a writer's last bytes short, so shutdown starts it only
/// once the writers of released connections have ended. A writer that ended
/// without finishing is release's to report.
#[test]
fn shutdown_closes_only_after_the_writers_and_leaves_their_failure_for_release() {
	let endpoint = direct_endpoint(100);
	let writer = endpoint.writers.acquire();
	assert_eq!(shutdown_endpoint(&endpoint), WOULD_BLOCK as i32);
	assert_eq!(shutdown_endpoint(&endpoint), WOULD_BLOCK as i32);
	let started = endpoint.ep.closed();
	let early = endpoint
		.rt
		.block_on(async { tokio::time::timeout(SILENT_CLOSE_TIMEOUT, started).await });
	assert!(early.is_err(), "the close started under a writer");

	drop(writer);
	wait_for_shutdown_record(&endpoint);
	wait_for_close_start(&endpoint);
	assert_eq!(shutdown_endpoint(&endpoint), 0);
	assert_eq!(free_endpoint(endpoint), -1);
}

/// The accept and shutdown records share subject zero and stay two records.
#[test]
fn a_shutdown_record_does_not_merge_with_an_accept_record() {
	let readiness = crate::Readiness::new().unwrap();
	readiness.signal(0, EV_ACCEPT);
	readiness.signal(0, EV_SHUTDOWN);
	readiness.signal(0, EV_ACCEPT);
	let mut events: Vec<u32> = drain_records(&readiness, 8).iter().map(|event| event.events).collect();
	events.sort_unstable();
	assert_eq!(events, [EV_ACCEPT, EV_SHUTDOWN]);
}

/// Shutdown spends release's waits without blocking and says so once. A
/// datagram that arrives afterward would earn a waiting release the whole
/// drain, so a release that returns with the drain still running waited for
/// nothing.
#[test]
fn release_after_a_finished_shutdown_does_not_wait_again() {
	let (endpoint, socket, from) = dial_silent_port();
	let observer = endpoint.ep.clone();
	assert_eq!(shutdown_endpoint(&endpoint), WOULD_BLOCK as i32);
	wait_for_shutdown_record(&endpoint);
	assert_eq!(shutdown_endpoint(&endpoint), 0);

	let readiness = endpoint.readiness.get().expect("shutdown creates the channel").clone();
	let deadline = Instant::now() + STEP_DEADLINE;

	socket.send_to(b"answer", from).unwrap();
	while endpoint.ep.metrics().socket.recv_datagrams.get() == 0 {
		assert!(Instant::now() < deadline, "the answer arrives");
		std::thread::sleep(Duration::from_millis(1));
	}
	assert!(
		drain_records(&readiness, 8)
			.iter()
			.all(|event| event.events != EV_SHUTDOWN)
	);
	// A host stalled past iroh's own drain has already closed the endpoint,
	// and then this release has nothing left to show.
	let draining = !observer.is_closed();
	assert_eq!(free_endpoint(endpoint), 0);
	assert!(
		!draining || !observer.is_closed(),
		"release waited for the drain shutdown had already bounded"
	);
}

/// A release that arrives while shutdown is still waiting does not return
/// before the close has had its bound.
#[test]
fn release_during_a_shutdown_still_waits_for_the_close() {
	let (endpoint, _socket, _) = dial_silent_port();
	let started = Instant::now();
	assert_eq!(shutdown_endpoint(&endpoint), WOULD_BLOCK as i32);
	assert_eq!(free_endpoint(endpoint), 0);
	assert!(
		started.elapsed() >= SILENT_CLOSE_TIMEOUT,
		"release did not wait for the close"
	);
}

/// One datagram that arrives during the short wait earns the whole drain,
/// whatever it says, because the counter is read when the short wait ends.
#[test]
fn an_answer_during_the_short_wait_earns_the_whole_drain() {
	/// Time for a loaded host to deliver the answer, and still shorter than the
	/// three seconds QUIC drains a connection that has no measured round trip.
	const SILENT_BOUND: Duration = Duration::from_secs(2);
	/// Puts the answer well after the wait began, so a counter read at the start
	/// of the wait sees zero.
	const INTO_THE_WAIT: Duration = Duration::from_millis(20);

	let (endpoint, socket, from) = dial_silent_port();
	std::thread::scope(|scope| {
		scope.spawn(|| {
			// The wait below is what starts the close.
			wait_for_close_start(&endpoint);
			std::thread::sleep(INTO_THE_WAIT);
			assert_eq!(endpoint.ep.metrics().socket.recv_datagrams.get(), 0);
			socket.send_to(b"answer", from).unwrap();
		});
		let started = Instant::now();
		assert_eq!(
			endpoint.rt.block_on(endpoint.close.wait_with_silent_bound(
				SILENT_BOUND,
				&endpoint.ep,
				endpoint.rt.handle()
			)),
			Ok(())
		);
		assert!(endpoint.ep.is_closed(), "the wait returned before the close finished");
		assert!(
			started.elapsed() > SILENT_BOUND,
			"the drain was too short to tell the two bounds apart"
		);
	});
}
