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

/// The failure of an accepted session whose partner sends `malformed` behind
/// its hello, in the same read when `together` is set.
async fn failure_of(malformed: &[u8], together: bool) -> crate::Error {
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
		if together {
			first.extend_from_slice(malformed);
		}
		to_server.write_all(&first).await.unwrap();
		let hello = read_frame(&mut to_server).await;
		from_client.write_all(&hello).await.unwrap();
	};
	let (dialed, accepted, ()) = tokio::join!(
		Session::dial_over(&client, &locator, left, budget),
		Session::accept_channel(&server, transport, channel, budget),
		relay
	);
	let (dialed, accepted) = (dialed.unwrap(), accepted.unwrap());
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
	drop(dialed);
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
				assert_eq!(Some(cause), fed.abort());
				assert_eq!(cause.domain, AbortDomain::Codec);
				assert_eq!(held.kind(), ErrorKind::Session, "{held:?}");
				assert!(held.to_string().contains(&cause.error_name), "{held}");
			}
		})
		.await;
}
