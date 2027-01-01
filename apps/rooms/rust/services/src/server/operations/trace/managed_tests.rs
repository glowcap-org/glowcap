//! Production startup follows exact saved trace custody and managed admission.
use crate::session::{Config, Dial, Peer, Transport};
use futures_util::{SinkExt, StreamExt};
use rooms_application::{
	content::{
		permissions::Permission,
		session::{self, custody, workspace::Operations},
	},
	fields::List,
	session::operations::{Snapshot, mutation::Kind},
};
use rooms_glowcap::client::workspace::Import;
use rooms_testing::scratch::Scratch;
use std::{num::NonZeroU64, rc::Rc, time::Duration};
use tokio_tungstenite::tungstenite::{
	Message,
	protocol::{CloseFrame, frame::coding::CloseCode},
};

fn coordinate(slot: u64) -> custody::Coordinate {
	custody::Coordinate {
		role: custody::Role::Operations,
		key: custody::FieldKey::new(NonZeroU64::new(slot).unwrap(), NonZeroU64::new(1).unwrap()),
	}
}
async fn connected(local: &crate::session::Local, selected: custody::Coordinate, expected: bool) -> String {
	tokio::time::timeout(Duration::from_secs(5), async {
		loop {
			if let Snapshot::Trace(status) = local.workspace.trace_snapshot(selected).await.unwrap()
				&& status.connected == expected
				&& (expected || (status.refusal.as_ref().is_some() && status.url.text().utf16().next().is_some()))
			{
				return serde_json::to_string(&status).unwrap();
			}
			tokio::time::sleep(Duration::from_millis(10)).await;
		}
	})
	.await
	.expect("trace publication state deadline")
}
struct CaptureRequest(Rc<std::cell::RefCell<String>>);
impl tokio_tungstenite::tungstenite::handshake::server::Callback for CaptureRequest {
	fn on_request(
		self,
		request: &tokio_tungstenite::tungstenite::handshake::server::Request,
		response: tokio_tungstenite::tungstenite::handshake::server::Response,
	) -> std::result::Result<
		tokio_tungstenite::tungstenite::handshake::server::Response,
		tokio_tungstenite::tungstenite::handshake::server::ErrorResponse,
	> {
		*self.0.borrow_mut() = request.uri().to_string();
		Ok(response)
	}
}
#[tokio::test]
async fn session_peer_trace_uses_exact_recipe_retires_on_narrowing_and_recovers() {
	rooms_testing::local_set::run_within(Duration::from_secs(25), scenario(false)).await;
}
#[tokio::test]
async fn session_peer_trace_records_exporter_close_4403() {
	rooms_testing::local_set::run_within(Duration::from_secs(25), scenario(true)).await;
}
async fn scenario(refused: bool) {
	let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
	let endpoint = format!("ws://{}/deployment/publish", listener.local_addr().unwrap());
	let (closed, mut endings) = tokio::sync::mpsc::channel(4);
	let server = tokio::task::spawn_local(async move {
		loop {
			let (stream, _) = listener.accept().await.unwrap();
			let request = Rc::new(std::cell::RefCell::new(String::new()));
			let mut ws = tokio_tungstenite::accept_hdr_async(stream, CaptureRequest(request.clone()))
				.await
				.unwrap();
			assert_eq!(
				&*request.borrow(),
				"/deployment/publish",
				"the capability never rides the route"
			);
			let presented = ws.next().await.unwrap().unwrap();
			assert_eq!(
				presented.to_text().unwrap(),
				"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
				"the producer's first message is its capability"
			);
			if refused {
				ws.close(Some(CloseFrame {
					code: CloseCode::from(4403),
					reason: "exact exporter refused this capability".into(),
				}))
				.await
				.unwrap();
			} else {
				ws.send(Message::text(
					r#"{"v":1,"sim_t_ns":0,"kind":"trace.publish-ready","epoch":1}"#,
				))
				.await
				.unwrap();
			}
			while let Some(Ok(message)) = ws.next().await {
				if matches!(message, Message::Close(_)) {
					// The WebSocket reader queued its protocol reply. Complete that
					// handshake before retiring the TCP stream.
					let _ = ws.flush().await;
					break;
				}
			}
			let _ = closed.send(()).await;
		}
	});
	let timeline = super::Trace::start(
		"127.0.0.1:0".parse().unwrap(),
		"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef".into(),
		Some(endpoint.clone()),
		None,
		Rc::new(|_| {}),
	)
	.await
	.unwrap();
	let temp = Scratch::create("managed-trace");
	let mut peer = Peer::open(tcp_config(temp.to_path_buf()), Rc::new(|_| {}))
		.await
		.unwrap();
	let local = peer.local().unwrap();
	let reference = local.host.enliven(&timeline.sturdyref).await.unwrap();
	let mut snapshot = local.workspace.snapshot().await.unwrap();
	snapshot.intent.operations = List::new(vec![Operations {
		kind: Kind::Trace,
		handle: coordinate(1),
		connection: None,
	}])
	.unwrap();
	local
		.workspace
		.prepare_acquisition(
			snapshot.revision,
			vec![Import {
				coordinate: coordinate(1),
				reference,
				uri: Some(timeline.sturdyref.clone()),
			}],
			&[],
			&snapshot.intent,
		)
		.unwrap()
		.submit()
		.await
		.unwrap();
	assert_eq!(
		local.workspace.custody_recipe(coordinate(1)).await.unwrap(),
		Some(timeline.sturdyref.clone())
	);
	let status = connected(&local, coordinate(1), !refused).await;
	if refused {
		assert!(status.contains("refused"), "{status}");
	} else {
		assert!(status.contains(&endpoint));
		let permissions: Vec<_> = session::SUPPORTED
			.iter()
			.filter(|permission| **permission != Permission::ShareCustody)
			.map(|permission| permission.key())
			.collect();
		let policy = rooms_glowcap::policy::descriptor().unwrap();
		let terms = policy.value_for_kind(session::KIND, &permissions, &[]).unwrap();
		let revision = glowcap::loam::control_revision(&local.host, local.management.reference())
			.await
			.unwrap();
		local
			.management
			.set_policy(local.management.mutation_sequence().await.unwrap(), revision, terms)
			.await
			.unwrap();
		tokio::time::timeout(Duration::from_secs(5), endings.recv())
			.await
			.expect("narrowing retires the exact producer socket")
			.unwrap();
		assert!(!connected(&local, coordinate(1), false).await.is_empty());
		let all: Vec<_> = session::SUPPORTED.iter().map(|permission| permission.key()).collect();
		let terms = policy.value_for_kind(session::KIND, &all, &[]).unwrap();
		let revision = glowcap::loam::control_revision(&local.host, local.management.reference())
			.await
			.unwrap();
		local
			.management
			.set_policy(local.management.mutation_sequence().await.unwrap(), revision, terms)
			.await
			.unwrap();
		connected(&local, coordinate(1), true).await;
		let mut snapshot = local.workspace.snapshot().await.unwrap();
		snapshot.intent.operations = List::new(vec![]).unwrap();
		local
			.workspace
			.prepare_acquisition(snapshot.revision, vec![], &[], &snapshot.intent)
			.unwrap()
			.submit()
			.await
			.unwrap();
		tokio::time::timeout(Duration::from_secs(5), endings.recv())
			.await
			.expect("selection replacement retires its producer socket")
			.unwrap();
	}
	peer.close().await.unwrap();
	timeline.close().await;
	server.abort();
}

fn tcp_config(state: std::path::PathBuf) -> Config {
	Config {
		memory: Default::default(),
		admission: rooms_application::admission::Settings::defaults(4096, 8),
		state,
		transport: Transport::Tcp {
			profile: rooms_platform::serving::TcpProfile::Plain,
			bind: "127.0.0.1".into(),
			port: 0,
			announce: None,
		},
		checkpoint: None,
		readiness_file: None,
		relay_url: None,
		relay_alias_url: None,
		onion_socks: None,
		dial_transports: vec![Dial::Tcp],
		ice_servers: vec![],
	}
}

#[tokio::test]
async fn trace_web_channel_requires_swiss_at_fetch_and_refuses_unknown_routes() {
	rooms_testing::local_set::run_within(Duration::from_secs(20), async {
		let swiss = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
		let timeline = super::Trace::start(
			"127.0.0.1:0".parse().unwrap(),
			swiss.into(),
			None,
			None,
			Rc::new(|_| {}),
		)
		.await
		.unwrap();
		let parsed = glowcap::parse_sturdyref(&timeline.sturdyref, glowcap::CaptpVersion::V1_0).unwrap();
		let glowcap::HintValue::String(endpoint) =
			parsed.locator.hints.get(rooms_application::web::channel::HINT).unwrap()
		else {
			panic!("exact browser channel missing");
		};
		let (ws, _) = tokio_tungstenite::connect_async(endpoint).await.unwrap();
		let host = glowcap::Host::from_seed([219; 32]).unwrap();
		let session = glowcap::Session::dial_channel(
			&host,
			&parsed.locator,
			rooms_platform::websocket::WsBytes::new(ws).into_channel(),
			Some(Duration::from_secs(5)),
			None,
		)
		.await
		.unwrap();
		assert!(
			session.fetch("wrong-swiss").await.is_err(),
			"opening the channel grants no trace capability"
		);
		let trace = session.fetch(swiss).await.unwrap();
		let inbox = host.spawn(|_, _| Ok(glowcap::Argument::Void)).unwrap();
		session.send(&trace, "subscribe", &[inbox.into()]).await.unwrap();
		for route in [
			format!("ws://127.0.0.1:{}/unknown?cap={swiss}", timeline.address.port()),
			format!("ws://127.0.0.1:{}/captp?cap={swiss}", timeline.address.port()),
			format!("ws://127.0.0.1:{}/", timeline.address.port()),
		] {
			let (mut ws, _) = tokio_tungstenite::connect_async(route).await.unwrap();
			let Some(Ok(Message::Close(Some(close)))) = ws.next().await else {
				panic!("unadmitted route was not closed");
			};
			assert_eq!(close.code, CloseCode::from(4403));
		}
		drop(trace);
		session.close(glowcap::PendingWork::Cancel).await.unwrap();
		host.close(glowcap::PendingWork::Cancel).await.unwrap();
		timeline.close().await;
	})
	.await;
}

#[tokio::test]
async fn a_publisher_socket_takes_a_record_line_and_closes_a_longer_message_by_its_size() {
	use rooms_application::server::trace::{MAX_SOCKET_MESSAGE_BYTES, PUBLISH_PATH};
	rooms_testing::local_set::run_within(Duration::from_secs(20), async {
		let swiss = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
		let timeline = super::Trace::start(
			"127.0.0.1:0".parse().unwrap(),
			swiss.into(),
			None,
			None,
			Rc::new(|_| {}),
		)
		.await
		.unwrap();
		let route = format!("ws://127.0.0.1:{}{PUBLISH_PATH}", timeline.address.port());
		let (mut ws, _) = tokio_tungstenite::connect_async(route).await.unwrap();
		ws.send(Message::Text(swiss.into())).await.unwrap();
		assert!(
			matches!(ws.next().await, Some(Ok(Message::Text(_)))),
			"an admitted publisher is told it may publish"
		);
		// A message as long as a record line may be is read, and refused only
		// as a record. The socket still answers.
		ws.send(Message::Text("x".repeat(MAX_SOCKET_MESSAGE_BYTES).into()))
			.await
			.unwrap();
		ws.send(Message::Ping(Vec::new().into())).await.unwrap();
		assert!(matches!(ws.next().await, Some(Ok(Message::Pong(_)))));
		// One byte more is refused at its header. The endpoint still takes the
		// rest of the message off the connection, so its close arrives.
		ws.send(Message::Text("x".repeat(MAX_SOCKET_MESSAGE_BYTES + 1).into()))
			.await
			.unwrap();
		let Some(Ok(Message::Close(Some(close)))) = ws.next().await else {
			panic!("a publisher past the bound was not told why it was closed");
		};
		assert_eq!(close.code, CloseCode::Size);
		assert!(close.reason.contains(&MAX_SOCKET_MESSAGE_BYTES.to_string()));
		// The endpoint lets the connection go once the publisher is quiet.
		while let Some(Ok(_)) = ws.next().await {}
		timeline.close().await;
	})
	.await;
}

#[tokio::test]
async fn trace_bind_refusal_names_the_listener_and_address() {
	rooms_testing::local_set::run_within(Duration::from_secs(15), async {
		let held = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
		let address = held.local_addr().unwrap();
		let Err(error) = super::Trace::start(address, "trace-bind-proof".into(), None, None, Rc::new(|_| {})).await
		else {
			panic!("a held trace address was bound twice");
		};
		let refusal = error.to_string();
		assert!(
			refusal.starts_with(&format!("binding the trace listener at {address} failed: ")),
			"{refusal}"
		);
	})
	.await;
}

#[tokio::test]
async fn trace_bind_selects_interface_and_preserves_capability_admission() {
	rooms_testing::local_set::run_within(Duration::from_secs(15), async {
		for bind in ["127.0.0.2:0", "0.0.0.0:0", "[::1]:0", "[::]:0"] {
			let swiss = "trace-bind-proof";
			let timeline = super::Trace::start(bind.parse().unwrap(), swiss.into(), None, None, Rc::new(|_| {}))
				.await
				.unwrap();
			let parsed = glowcap::parse_sturdyref(&timeline.sturdyref, glowcap::CaptpVersion::V1_0).unwrap();
			let expected = crate::local_address(bind.parse().unwrap());
			let mut address = expected;
			address.set_port(timeline.address.port());
			assert_eq!(parsed.locator.designator, address.to_string());
			// Wildcard listeners must accept another interface, not just the
			// loopback address their same-process clients use.
			let reached = if bind == "0.0.0.0:0" {
				format!("127.0.0.2:{}", timeline.address.port())
			} else {
				address.to_string()
			};
			let (ws, _) = tokio_tungstenite::connect_async(format!("ws://{reached}/captp"))
				.await
				.unwrap();
			let host = glowcap::Host::from_seed([220; 32]).unwrap();
			let session = glowcap::Session::dial_channel(
				&host,
				&parsed.locator,
				rooms_platform::websocket::WsBytes::new(ws).into_channel(),
				Some(Duration::from_secs(3)),
				None,
			)
			.await
			.unwrap();
			assert!(session.fetch("wrong-swiss").await.is_err());
			session.fetch(swiss).await.unwrap();
			session.close(glowcap::PendingWork::Cancel).await.unwrap();
			timeline.close().await;
			host.close(glowcap::PendingWork::Cancel).await.unwrap();
		}
	})
	.await;
}
