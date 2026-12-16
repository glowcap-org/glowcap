//! The key agreement group an endpoint negotiates: the hybrid group with
//! another glowcap endpoint, and X25519 with a peer that offers nothing else.

use crate::ALPN;
use crate::tests::{direct_endpoint, free_endpoint};
use iroh::Endpoint;
use iroh::endpoint::{Connection, presets};
use rustls::NamedGroup;
use std::sync::Arc;

fn negotiated_group(conn: &Connection) -> NamedGroup {
	let data = conn.handshake_data().expect("a connected handshake has data");
	let data = data
		.downcast::<noq::crypto::rustls::HandshakeData>()
		.expect("the handshake is rustls");
	data.negotiated_key_exchange_group
		.expect("a finished handshake names its group")
}

#[test]
fn two_endpoints_agree_on_the_hybrid_group() {
	let client = direct_endpoint(5_000);
	let server = direct_endpoint(5_000);
	let (dialed, accepted) = client.rt.block_on(async {
		let (dialed, accepted) = tokio::join!(client.ep.connect(server.ep.addr(), ALPN), async {
			server.ep.accept().await.unwrap().await.unwrap()
		});
		(dialed.unwrap(), accepted)
	});
	assert_eq!(negotiated_group(&dialed), NamedGroup::X25519MLKEM768);
	assert_eq!(negotiated_group(&accepted), NamedGroup::X25519MLKEM768);
	drop((dialed, accepted));
	assert_eq!(free_endpoint(client), 0);
	assert_eq!(free_endpoint(server), 0);
}

/// A partner bound the way iroh binds by default, with elliptic-curve groups
/// alone. It connects in both directions and the group is X25519.
#[test]
fn a_peer_offering_only_elliptic_curves_still_connects() {
	let host = direct_endpoint(5_000);
	let mut curves_only = rustls::crypto::aws_lc_rs::default_provider();
	curves_only
		.kx_groups
		.retain(|group| group.name() != NamedGroup::X25519MLKEM768);
	host.rt.block_on(async {
		let partner = Endpoint::builder(presets::Minimal)
			.crypto_provider(Arc::new(curves_only))
			.alpns(vec![ALPN.to_vec()])
			.bind()
			.await
			.unwrap();
		let (dialed, accepted) = tokio::join!(host.ep.connect(partner.addr(), ALPN), async {
			partner.accept().await.unwrap().await.unwrap()
		});
		assert_eq!(negotiated_group(&dialed.unwrap()), NamedGroup::X25519);
		drop(accepted);
		let (dialed, accepted) = tokio::join!(partner.connect(host.ep.addr(), ALPN), async {
			host.ep.accept().await.unwrap().await.unwrap()
		});
		assert_eq!(negotiated_group(&accepted), NamedGroup::X25519);
		drop(dialed);
		partner.close().await;
	});
	assert_eq!(free_endpoint(host), 0);
}
