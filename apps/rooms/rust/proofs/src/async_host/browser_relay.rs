//! Rust relay profiles over the actual Rooms web server's rendezvous service.
use glowcap::{Argument, HintValue, Locator, PendingWork, browser::relay};
use rooms_browser::{ice, platform::Platform, transport};
use std::time::Duration;
use wasm_bindgen::prelude::*;

fn locator(transport: &str, designator: &str, route: &str) -> Locator {
	let mut locator = Locator::bare(transport, designator);
	locator.hint_wire_form = glowcap::HintWireForm::Map;
	locator
		.hints
		.insert("rendezvous-relay".into(), HintValue::String(route.into()));
	locator
}

#[wasm_bindgen]
pub fn rooms_browser_relay_routes_contract() {
	let corpus: serde_json::Value =
		serde_json::from_str(include_str!("../../../../../../test/net/fixtures/relay_routes.json")).unwrap();
	let key = corpus["designator"].as_str().unwrap();
	// A sealed relay door is named by the sealed name and meets at its key,
	// the name's first 64 characters (ADR-0082).
	let sealed = format!("{key}{}", "ab".repeat(32));
	for (profile, designator) in [
		(glowcap::TRANSPORT_CLEAR_KEYED_RELAY, key),
		(glowcap::TRANSPORT_NOISE_RELAY, sealed.as_str()),
	] {
		for accepted in corpus["accepted"].as_array().unwrap() {
			let route = accepted["route"].as_str().unwrap();
			let rendered = relay::dial_url(&locator(profile, designator, route)).unwrap();
			assert_eq!(
				rendered,
				format!("{route}{}rendezvous={key}", if route.contains('?') { '&' } else { '?' })
			);
			let url = web_sys::Url::new(&rendered).unwrap();
			assert_eq!(
				format!("{}{}", url.pathname(), url.search()),
				accepted["request_target"].as_str().unwrap()
			);
		}
		for rejected in corpus["rejected"].as_array().unwrap() {
			assert!(relay::dial_url(&locator(profile, designator, rejected.as_str().unwrap())).is_err());
		}
		let oversized = format!("ws://localhost/{}", "x".repeat(4096));
		assert!(relay::dial_url(&locator(profile, designator, &oversized)).is_err());
		assert!(relay::dial_url(&locator(profile, "not-a-key", "ws://localhost/relay")).is_err());
	}
}

#[wasm_bindgen]
pub async fn rooms_browser_relay_contract(
	route: String,
	register: String,
	profile: String,
	registered: js_sys::Promise,
) -> String {
	super::install_panic_hook();
	tokio::task::LocalSet::new()
		.run_until(async move {
			let caller = super::browser_memory::host();
			let receiver = super::browser_memory::host();
			let ice = ice::Source::new("/ice");
			let runtime = transport::open_for_proof::<Platform, _>(
				&caller,
				Some(super::page_server()),
				|_, _| {
					Err(rooms_runtime::Error::invalid(
						"relay fixture has no signaling directory",
					))
				},
				ice.clone(),
			)
			.await
			.unwrap();
			let designator = if profile == glowcap::TRANSPORT_NOISE_RELAY {
				receiver.sealed_designator().unwrap()
			} else {
				receiver.designator().unwrap()
			};
			let locator = locator(&profile, &designator, &route);
			receiver.set_advertised_locator(&locator).unwrap();
			receiver
				.publish("echo", || Box::new(|_, args| Ok(Argument::List(args.to_vec()))))
				.unwrap();
			caller.publish("callback", || Box::new(|_, _| Ok(true.into()))).unwrap();
			let accepting = relay::accept(&receiver, &locator, &register, Duration::from_secs(5));
			let dialing = async {
				// The fixture observes the host registration's WebSocket OPEN,
				// which follows admission. No timing delay guesses that it is ready.
				js_sys::futures::JsFuture::from(registered).await.unwrap();
				runtime.connect(&locator, Default::default()).await.unwrap()
			};
			let (accepted, session) = tokio::join!(accepting, dialing);
			let accepted = accepted.unwrap();
			let authenticated = profile == glowcap::TRANSPORT_NOISE_RELAY;
			for session in [&accepted, &session] {
				assert_eq!(
					session.partner_identity().unwrap().provenance
						== glowcap::DurableProvenance::AuthenticatedTransport,
					authenticated
				);
			}
			let echo = session.fetch("echo").await.unwrap();
			let payload = vec![Argument::String("Rust browser rendezvous".into())];
			assert_eq!(
				session.send(&echo, "echo", &payload).await.unwrap(),
				Argument::List(payload)
			);
			let memory = super::browser_memory::exercise(&receiver, &session, &accepted, &echo).await;
			let callback = accepted.fetch("callback").await.unwrap();
			assert_eq!(accepted.send(&callback, "call", &[]).await.unwrap(), true.into());
			drop((echo, callback, accepted, session));
			let (a, b) = tokio::join!(runtime.close(PendingWork::Cancel), receiver.close(PendingWork::Cancel));
			a.unwrap();
			b.unwrap();
			ice.close().await.unwrap();
			memory
		})
		.await
}
