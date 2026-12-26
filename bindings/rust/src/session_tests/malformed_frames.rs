//! A malformed frame ends the session with the failure the Host names, whether
//! the frame arrives on its own or in one read with the partner's hello.
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use super::ending_stream::EndingClose;
use super::support::*;

/// Read one whole outer frame, its length prefix included.
async fn read_frame(from: &mut tokio::io::DuplexStream) -> Vec<u8> {
	let mut frame = Vec::new();
	while frame.last() != Some(&b':') {
		frame.push(from.read_u8().await.unwrap());
	}
	let length: usize = std::str::from_utf8(&frame[..frame.len() - 1]).unwrap().parse().unwrap();
	let body = frame.len();
	frame.resize(body + length, 0);
	from.read_exact(&mut frame[body..]).await.unwrap();
	frame
}

/// Sessions of two Hosts whose bytes the test carries.
struct Carried {
	server: Host,
	client: Host,
	dialed: Session,
	accepted: Session,
	from_client: tokio::io::DuplexStream,
	to_server: tokio::io::DuplexStream,
}

/// Connect a client to a server, with `behind` in one read with its hello.
async fn carry(behind: &[u8]) -> Carried {
	let (server, client) = (Host::new_host(), Host::new_host());
	let locator = crate::Locator::bare(crate::abi_constants::TRANSPORT_TCP, "127.0.0.1:9017");
	server.set_advertised_locator(&locator).unwrap();
	let (left, mut from_client) = tokio::io::duplex(1 << 16);
	let (mut to_server, right) = tokio::io::duplex(1 << 16);
	let (reader, writer) = tokio::io::split(right);
	let channel = crate::Channel::byte_stream(reader, writer, EndingClose);
	let transport = crate::session::AcceptedTransport {
		transport: "tcp",
		designator: crate::session::ChannelDesignator::Address("127.0.0.1:9017"),
		local_address: "127.0.0.1:9017",
		verified_channel_key: None,
	};
	let budget = Some(Duration::from_secs(5));
	let relay = async {
		let mut first = read_frame(&mut from_client).await;
		first.extend_from_slice(behind);
		to_server.write_all(&first).await.unwrap();
		let hello = read_frame(&mut to_server).await;
		from_client.write_all(&hello).await.unwrap();
	};
	let (dialed, accepted, ()) = tokio::join!(
		Session::dial_over(&client, &locator, left, budget),
		Session::accept_channel(&server, transport, channel, budget),
		relay
	);
	Carried {
		server,
		client,
		dialed: dialed.unwrap(),
		accepted: accepted.unwrap(),
		from_client,
		to_server,
	}
}

/// The failure of an accepted session whose partner sends `malformed` behind
/// its hello, in the same read when `together` is set.
async fn failure_of(malformed: &[u8], together: bool) -> crate::Error {
	let Carried {
		server,
		client,
		dialed,
		accepted,
		from_client,
		mut to_server,
	} = carry(if together { malformed } else { b"" }).await;
	if !together {
		tokio::time::sleep(Duration::from_secs(1)).await;
		assert!(accepted.is_open());
		to_server.write_all(malformed).await.unwrap();
	}
	let failure = accepted.serve().await.unwrap_err();
	assert_eq!(accepted.closed().await.unwrap_err(), failure);
	let mut sent = Vec::new();
	to_server.read_to_end(&mut sent).await.unwrap();
	assert!(
		sent.windows(8).any(|window| window == b"op:abort"),
		"the partner was sent no abort"
	);
	drop((dialed, from_client));
	// The Host may retain the failure this test asserts.
	let _ = server.close(crate::PendingWork::Cancel).await;
	let _ = client.close(crate::PendingWork::Cancel).await;
	failure
}

#[tokio::test(start_paused = true)]
async fn a_malformed_frame_held_behind_the_hello_names_its_own_failure() {
	LocalSet::new()
		.run_until(async {
			for malformed in [b"x".as_slice(), b"3:xyz"] {
				let fed = failure_of(malformed, false).await;
				let held = failure_of(malformed, true).await;
				let cause = held.abort().expect("the held frame left no abort");
				assert_eq!(cause.domain, AbortDomain::Codec);
				assert!(held.to_string().contains(&cause.error_name), "{held}");
				assert_eq!(held.kind(), ErrorKind::Session);
				assert_eq!(held, fed);
			}
		})
		.await;
}

/// The partner aborted, and the Host has not yet delivered the session's
/// close. Bytes read in between are dropped and change nothing.
#[tokio::test(start_paused = true)]
async fn bytes_behind_the_partners_abort_are_no_failure() {
	LocalSet::new()
		.run_until(async {
			for behind in [None, Some(b"x".as_slice()), Some(b"3:xyz")] {
				let mut carried = carry(b"").await;
				carried.from_client.write_all(b"x").await.unwrap();
				let abort = read_frame(&mut carried.from_client).await;
				assert!(abort.windows(8).any(|window| window == b"op:abort"));
				let kicks = &carried.server.shared().kicks;
				kicks.starved.set(true);
				carried.to_server.write_all(&abort).await.unwrap();
				tokio::time::sleep(Duration::from_millis(1)).await;
				let session = &carried.accepted.shared;
				assert!(session.ended().unwrap(), "the abort ended nothing");
				assert!(!session.close_delivered());
				if let Some(behind) = behind {
					carried.to_server.write_all(behind).await.unwrap();
					tokio::time::sleep(Duration::from_millis(1)).await;
				}
				kicks.starved.set(false);
				assert_eq!(carried.accepted.serve().await, Ok(()), "{behind:?}");
				assert_eq!(carried.accepted.closed().await, Ok(()));
				carried.server.close(crate::PendingWork::Cancel).await.unwrap();
				// The Host may retain the failure this test gave it.
				let _ = carried.client.close(crate::PendingWork::Cancel).await;
			}
		})
		.await;
}

/// This side cancelled, and the Host has not yet delivered the session's close.
/// Bytes read in between are dropped, and the close reports no failure.
#[tokio::test(start_paused = true)]
async fn bytes_behind_a_cancel_are_no_failure() {
	LocalSet::new()
		.run_until(async {
			for behind in [b"x".as_slice(), b"3:xyz"] {
				let mut carried = carry(b"").await;
				let kicks = &carried.server.shared().kicks;
				kicks.starved.set(true);
				let cancel = async {
					let closed = carried.accepted.close(crate::PendingWork::Cancel).await;
					assert_eq!(closed, Ok(()), "{behind:?}");
				};
				let late = async {
					tokio::time::sleep(Duration::from_millis(1)).await;
					let session = &carried.accepted.shared;
					assert!(session.ended().unwrap(), "the cancel ended nothing");
					assert!(!session.close_delivered());
					carried.to_server.write_all(behind).await.unwrap();
					tokio::time::sleep(Duration::from_millis(1)).await;
					kicks.starved.set(false);
				};
				tokio::join!(cancel, late);
				assert_eq!(carried.accepted.serve().await, Ok(()));
				assert!(
					carried
						.server
						.take_failures()
						.unwrap()
						.iter()
						.all(|failure| failure.operation == "host.drain")
				);
				carried.server.close(crate::PendingWork::Cancel).await.unwrap();
				// The Host may retain the end of a session its partner cancelled.
				let _ = carried.client.close(crate::PendingWork::Cancel).await;
			}
		})
		.await;
}
