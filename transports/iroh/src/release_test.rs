//! Release of a connection that holds accepted bytes: the partner reads all of
//! them, and a partner that cannot take them ends the wait, not the endpoint.

use crate::conn::{glowcap_iroh_sidecar_conn_free, glowcap_iroh_sidecar_conn_read, glowcap_iroh_sidecar_conn_write};
use crate::lifecycle_test::{drain_ready_records, set_nonblocking, try_write};
use crate::tests::{direct_endpoint, free_endpoint};
use crate::{ALPN, AcceptedRaw, EV_CLOSED, GlowcapIrohConn, GlowcapIrohEndpoint, make_conn};
use std::time::{Duration, Instant};

/// How long a test waits for a step that is certain to come.
const STEP_DEADLINE: Duration = Duration::from_secs(10);

/// A connection handle a test moves to the thread that reads it.
struct Handle(*mut GlowcapIrohConn);

// SAFETY: the connection's blocking calls take their own locks, and each test
// frees the handle only once.
unsafe impl Send for Handle {}

fn write(conn: *mut GlowcapIrohConn, bytes: &[u8]) -> isize {
	// SAFETY: `conn` is a live handle its test frees later, and `bytes` is a live slice of the length passed.
	unsafe { glowcap_iroh_sidecar_conn_write(conn, bytes.as_ptr(), bytes.len()) }
}

fn read(conn: *mut GlowcapIrohConn, buf: &mut [u8]) -> isize {
	// SAFETY: `conn` is a live handle, and `buf` is a writable slice of the length passed.
	unsafe { glowcap_iroh_sidecar_conn_read(conn, buf.as_mut_ptr(), buf.len()) }
}

fn free(conn: *mut GlowcapIrohConn) -> i32 {
	// SAFETY: `conn` is the owned handle `make_conn` returned, freed once and not used again.
	unsafe { glowcap_iroh_sidecar_conn_free(conn) }
}

/// Dial `server` from `client` and mint both ends as blocking connections. The
/// dialer's first bytes make the stream visible to its partner, so they cross
/// here and the accepted end has read them.
fn blocking_pair(
	client: &GlowcapIrohEndpoint,
	server: &GlowcapIrohEndpoint,
) -> (*mut GlowcapIrohConn, *mut GlowcapIrohConn) {
	let (dialed, accepted) = client.rt.block_on(async {
		let (dialed, accepted) = tokio::join!(client.ep.connect(server.ep.addr(), ALPN), async {
			server.ep.accept().await.unwrap().await.unwrap()
		});
		(dialed.unwrap(), accepted)
	});
	let (send, recv) = client.rt.block_on(dialed.open_bi()).unwrap();
	let dialer = make_conn(
		client,
		AcceptedRaw {
			conn: dialed,
			send,
			recv,
		},
	)
	.unwrap();
	assert_eq!(write(dialer, b"open"), 4);
	let (send, recv) = server.rt.block_on(accepted.accept_bi()).unwrap();
	let acceptor = make_conn(
		server,
		AcceptedRaw {
			conn: accepted,
			send,
			recv,
		},
	)
	.unwrap();
	let mut opened = [0u8; 4];
	assert_eq!(read(acceptor, &mut opened), 4);
	(dialer, acceptor)
}

/// Read until the end of the stream, which a truncated stream also reaches.
fn read_to_end(conn: Handle) -> (Handle, Vec<u8>, isize) {
	let mut received = Vec::new();
	let mut buf = vec![0u8; 64 * 1024];
	loop {
		let n = read(conn.0, &mut buf);
		if n <= 0 {
			return (conn, received, n);
		}
		received.extend_from_slice(&buf[..n as usize]);
	}
}

#[test]
fn blocking_release_delivers_every_accepted_byte() {
	/// Larger than one congestion window, so most of it is unsent when the
	/// write returns.
	const FRAME: usize = 1 << 20;

	let client = direct_endpoint(5_000);
	let server = direct_endpoint(5_000);
	let frame: Vec<u8> = (0..FRAME).map(|i| (i / 4) as u8).collect();
	for round in 0..16 {
		let (dialer, acceptor) = blocking_pair(&client, &server);
		let acceptor = Handle(acceptor);
		let partner = std::thread::spawn(move || read_to_end(acceptor));
		assert_eq!(write(dialer, &frame), FRAME as isize);
		assert_eq!(free(dialer), 0, "round {round}: the partner acknowledged every byte");
		let (acceptor, received, end) = partner.join().unwrap();
		assert_eq!(end, 0, "round {round}: the partner reads a clean end");
		assert_eq!(received.len(), FRAME, "round {round}: release discarded accepted bytes");
		assert!(received == frame, "round {round}: the bytes differ");
		assert_eq!(free(acceptor.0), 0);
	}
	assert_eq!(free_endpoint(client), 0);
	assert_eq!(free_endpoint(server), 0);
}

fn endpoint_with_idle_timeout(idle_timeout_ms: u64) -> Box<GlowcapIrohEndpoint> {
	GlowcapIrohEndpoint::bind(
		None,
		crate::GlowcapIrohEndpointConfig {
			reachability: crate::REACH_DIRECT,
			connect_timeout_ms: 5_000,
			idle_timeout_ms,
			worker_threads: 0,
		},
	)
	.expect("a direct endpoint binds")
}

/// Stop a partner without a word, as a killed process does: its runtime ends
/// while its endpoint and connection are leaked, so neither sends a close.
fn vanish(partner: Box<GlowcapIrohEndpoint>, _leaked: *mut GlowcapIrohConn) {
	let GlowcapIrohEndpoint { ep, rt, .. } = *partner;
	std::mem::forget(ep);
	drop(rt);
}

/// A write that fails on a live connection is that connection's result: its
/// reads and writes answer -1, and the endpoint's later release succeeds.
#[test]
fn a_live_write_error_stays_with_its_connection() {
	let client = endpoint_with_idle_timeout(1_000);
	let server = direct_endpoint(5_000);
	let (conn, acceptor) = blocking_pair(&client, &server);
	assert_eq!(set_nonblocking(&client, conn), 0);
	vanish(server, acceptor);

	let deadline = Instant::now() + STEP_DEADLINE;
	while !drain_ready_records(&client)
		.iter()
		.any(|record| record.events & EV_CLOSED != 0)
	{
		assert!(
			Instant::now() < deadline,
			"the idle timeout reports the lost connection"
		);
		std::thread::sleep(Duration::from_millis(10));
	}
	// The queue admits this write, and the writer task then meets the lost connection.
	assert_eq!(try_write(conn, b"late"), 4);
	while try_write(conn, b"later") != -1 {
		assert!(
			Instant::now() < deadline,
			"the failed write reaches the connection's writes"
		);
		std::thread::sleep(Duration::from_millis(10));
	}
	let mut byte = 0u8;
	// SAFETY: `conn` is live, and `byte` is one writable byte.
	let read = unsafe { crate::nonblocking::calls::glowcap_iroh_sidecar_conn_try_read(conn, &mut byte, 1) };
	assert_eq!(read, -1);
	assert_eq!(free(conn), 0, "the readiness surface reports through its writes");
	assert_eq!(
		free_endpoint(client),
		0,
		"one lost connection failed the endpoint's release"
	);
}

/// Nothing acknowledges a vanished partner's bytes, so release ends when the
/// connection's idle timeout does. The release answers -1 and leaves the
/// endpoint's result alone.
#[test]
fn blocking_release_to_a_vanished_partner_is_bounded() {
	let client = endpoint_with_idle_timeout(1_000);
	let server = direct_endpoint(5_000);
	let (conn, acceptor) = blocking_pair(&client, &server);
	vanish(server, acceptor);
	assert_eq!(write(conn, b"late"), 4);
	let began = Instant::now();
	assert_eq!(free(conn), -1, "nothing acknowledged the last write");
	assert!(began.elapsed() < STEP_DEADLINE, "release outlived the idle timeout");
	assert_eq!(free_endpoint(client), 0);
}

/// A connection that wrote nothing owes its partner no bytes, so its release
/// never waits. The reactor frees unclaimed accepted connections this way.
#[test]
fn release_without_a_write_does_not_wait() {
	const IDLE_MS: u64 = 5_000;

	let server = endpoint_with_idle_timeout(IDLE_MS);
	let client = direct_endpoint(5_000);
	let (dialer, acceptor) = blocking_pair(&client, &server);
	vanish(client, dialer);
	let began = Instant::now();
	assert_eq!(free(acceptor), 0, "nothing was written, so nothing is lost");
	assert!(
		began.elapsed() < Duration::from_millis(IDLE_MS / 2),
		"release waited for a partner that owes no acknowledgement"
	);
	assert_eq!(free_endpoint(server), 0);
}

/// Two hosts that finish together both release. The one whose partner closed
/// first owes it nothing more and answers 0.
#[test]
fn release_after_the_partner_closed_succeeds() {
	let client = direct_endpoint(5_000);
	let server = direct_endpoint(5_000);
	let (dialer, acceptor) = blocking_pair(&client, &server);
	assert_eq!(write(dialer, b"last"), 4);
	let mut last = [0u8; 4];
	assert_eq!(read(acceptor, &mut last), 4);
	assert_eq!(free(acceptor), 0);
	assert_eq!(read(dialer, &mut last), 0, "the partner's close reads as an end");
	assert_eq!(free(dialer), 0);
	assert_eq!(free_endpoint(client), 0);
	assert_eq!(free_endpoint(server), 0);
}

/// A Rust host may drop its connection inside its own Tokio runtime.
#[test]
fn blocking_release_delivers_from_inside_a_tokio_runtime() {
	let client = direct_endpoint(5_000);
	let server = direct_endpoint(5_000);
	let (dialer, acceptor) = blocking_pair(&client, &server);
	assert_eq!(write(dialer, b"last"), 4);
	let ambient = tokio::runtime::Builder::new_current_thread().build().unwrap();
	ambient.block_on(async { assert_eq!(free(dialer), 0) });
	let (acceptor, received, end) = read_to_end(Handle(acceptor));
	assert_eq!((received.as_slice(), end), (&b"last"[..], 0));
	assert_eq!(free(acceptor.0), 0);
	assert_eq!(free_endpoint(client), 0);
	assert_eq!(free_endpoint(server), 0);
}
