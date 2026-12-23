//! Accept scenarios: a dialer that stalls delays no other dialer, and a
//! partner is granted the one stream a session uses.

use super::*;
use crate::conn::glowcap_iroh_sidecar_conn_free;
use crate::tests::{
	direct_endpoint, free_endpoint, glowcap_iroh_sidecar_accept_timeout, glowcap_iroh_sidecar_endpoint_drain_ready,
	handle,
};
use std::time::{Duration, Instant};

/// Far past the test's own waits, so a stalled dialer holds its place for the
/// whole test unless the acceptor serves around it.
const ESTABLISH_MS: u64 = 60_000;
const WAIT: Duration = Duration::from_secs(10);

/// Dial `server` and finish the handshake, then never open a stream.
fn dial_and_stall(dialer: &GlowcapIrohEndpoint, server: &GlowcapIrohEndpoint) {
	let (ep, addr) = (dialer.ep.clone(), server.ep.addr());
	dialer.rt.spawn(async move {
		let _conn = ep.connect(addr, ALPN).await;
		std::future::pending::<()>().await;
	});
}

/// Dial `server` after `delay` and open the session's stream.
fn dial_and_open(dialer: &GlowcapIrohEndpoint, server: &GlowcapIrohEndpoint, delay: Duration) {
	let (ep, addr) = (dialer.ep.clone(), server.ep.addr());
	dialer.rt.spawn(async move {
		tokio::time::sleep(delay).await;
		let conn = ep.connect(addr, ALPN).await.expect("the dial connects");
		let (mut send, _recv) = conn.open_bi().await.expect("the stream opens");
		send.write_all(b"open").await.expect("the stream carries bytes");
		std::future::pending::<()>().await;
	});
}

fn free_conn(conn: *mut GlowcapIrohConn) {
	assert!(!conn.is_null());
	// SAFETY: `conn` is the owned handle an accept returned, freed once here before its endpoint.
	unsafe { glowcap_iroh_sidecar_conn_free(conn) };
}

#[test]
fn blocking_accept_serves_a_dialer_behind_one_that_opens_no_stream() {
	let server = direct_endpoint(ESTABLISH_MS);
	let (stalled, healthy) = (direct_endpoint(ESTABLISH_MS), direct_endpoint(ESTABLISH_MS));
	dial_and_stall(&stalled, &server);
	dial_and_open(&healthy, &server, Duration::from_millis(300));

	let mut code = -1;
	let conn = glowcap_iroh_sidecar_accept_timeout(&server, WAIT.as_millis() as i32, &mut code);
	assert_eq!(code, DIAL_OK, "the dialer with a stream waited behind the one without");
	free_conn(conn);
	for endpoint in [stalled, healthy, server] {
		free_endpoint(endpoint);
	}
}

#[test]
fn evented_accept_serves_a_dialer_behind_one_that_opens_no_stream() {
	let server = direct_endpoint(ESTABLISH_MS);
	let (stalled, healthy) = (direct_endpoint(ESTABLISH_MS), direct_endpoint(ESTABLISH_MS));
	// SAFETY: `server` is a live endpoint the test owns for both calls below.
	let armed = unsafe { calls::glowcap_iroh_sidecar_endpoint_set_nonblocking_accept(handle(&server)) };
	assert_eq!(armed, 0);
	dial_and_stall(&stalled, &server);
	dial_and_open(&healthy, &server, Duration::from_millis(300));

	let deadline = Instant::now() + WAIT;
	let mut event = GlowcapIrohReadyEvent { subject: 0, events: 0 };
	while glowcap_iroh_sidecar_endpoint_drain_ready(&server, &mut event, 1) < 1 {
		assert!(
			Instant::now() < deadline,
			"the dialer with a stream waited behind the one without"
		);
		std::thread::sleep(Duration::from_millis(10));
	}
	assert_eq!(event.events & EV_ACCEPT, EV_ACCEPT);
	// SAFETY: as above.
	free_conn(unsafe { calls::glowcap_iroh_sidecar_endpoint_try_accept(handle(&server)) });
	for endpoint in [stalled, healthy, server] {
		free_endpoint(endpoint);
	}
}

#[test]
fn an_arrival_past_the_establishing_bound_is_refused() {
	let server = direct_endpoint(ESTABLISH_MS);
	let dialer = direct_endpoint(ESTABLISH_MS);
	// SAFETY: `server` is a live endpoint the test owns for the call.
	let armed = unsafe { calls::glowcap_iroh_sidecar_endpoint_set_nonblocking_accept(handle(&server)) };
	assert_eq!(armed, 0);
	dialer.rt.block_on(async {
		let mut stalled = Vec::new();
		for _ in 0..ACCEPT_QUEUE_BOUND {
			stalled.push(dialer.ep.connect(server.ep.addr(), ALPN).await.expect("a seat is free"));
		}
		let past = tokio::time::timeout(WAIT, dialer.ep.connect(server.ep.addr(), ALPN)).await;
		assert!(past.expect("the refusal is prompt").is_err());
	});
	for endpoint in [dialer, server] {
		free_endpoint(endpoint);
	}
}

#[test]
fn a_partner_is_granted_one_bidirectional_stream_and_nothing_else() {
	let server = direct_endpoint(ESTABLISH_MS);
	let dialer = direct_endpoint(ESTABLISH_MS);
	dialer.rt.block_on(async {
		let (dialed, accepted) = tokio::join!(dialer.ep.connect(server.ep.addr(), ALPN), async {
			server.ep.accept().await.unwrap().await.unwrap()
		});
		let dialed = dialed.unwrap();
		let (mut send, _recv) = dialed.open_bi().await.unwrap();
		send.write_all(b"open").await.unwrap();
		let _session = accepted.accept_bi().await.unwrap();

		let refused = Duration::from_millis(300);
		assert!(tokio::time::timeout(refused, dialed.open_bi()).await.is_err());
		assert!(tokio::time::timeout(refused, dialed.open_uni()).await.is_err());
		assert!(dialed.send_datagram(b"unread".to_vec().into()).is_err());
	});
	for endpoint in [dialer, server] {
		free_endpoint(endpoint);
	}
}
