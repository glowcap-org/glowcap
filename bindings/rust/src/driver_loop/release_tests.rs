//! When the loop's own session release runs, and what a refused one leaves.

use super::*;

fn open_loop(byte: u8) -> DriverLoop {
	let mut seed = [byte; 64];
	seed[32..].fill(!byte);
	let driver = DriverLoop::open(&Context::new().unwrap(), &seed, DriverLoopOptions::default()).unwrap();
	let netlayer = crate::tcp::Netlayer::new(crate::tcp::Config {
		profiles: crate::tcp::Profiles::TCP,
		..Default::default()
	})
	.unwrap();
	driver.add_provider(netlayer.transport_provider().unwrap()).unwrap();
	driver
}

/// The driver refuses a session release inside a callback, so one asked for
/// there waits for the callback to return.
#[tokio::test]
async fn a_release_asked_for_inside_a_callback_runs_after_it() {
	tokio::task::LocalSet::new()
		.run_until(async {
			let partner = open_loop(0x75);
			let listener = partner.listen("tcp", "127.0.0.1:0").unwrap();
			let lp = LoopShared::from_driver(open_loop(0x76), [0x76; 32], None);
			for _ in 0..1_000 {
				for event in partner.step(1).unwrap().unwrap_or_default() {
					if let LoopEvent::ListenerReady { .. } = event {
						partner.select_listener(listener).unwrap();
						let designator = partner.listener_locator(listener).unwrap().designator;
						let uri = crate::uri::format_peer_locator("tcp", &designator, "").unwrap();
						lp.driver.dial(&crate::uri::parse_locator(&uri).unwrap(), None).unwrap();
					}
				}
				lp.driver.advance(1).unwrap();
				if let Some(event) = lp.driver.next_event().unwrap() {
					let LoopEvent::Opened { session, .. } = event else {
						panic!("the dial did not open");
					};
					lp.unclaimed_sessions
						.borrow_mut()
						.insert(session, UnclaimedSession::Open);
					let callback = crate::trampoline::CallbackGuard::enter();
					lp.release_unclaimed_session(session);
					assert_eq!(lp.unclaimed_sessions.borrow().len(), 1, "released inside a callback");
					drop(callback);
					crate::finalizer::drain();
					assert!(lp.unclaimed_sessions.borrow().is_empty(), "never released");
					lp.close();
					return;
				}
			}
			panic!("the dial never opened");
		})
		.await;
}

/// No refusal of a session release clears with time, so it is recorded once and
/// the session is not released again.
#[tokio::test]
async fn a_refused_session_release_is_recorded_and_not_retried() {
	tokio::task::LocalSet::new()
		.run_until(async {
			let lp = LoopShared::from_driver(open_loop(0x77), [0x77; 32], None);
			let host = crate::host::Host::from_shared(lp.wrapper_host().unwrap());
			// The driver refuses a null handle for good.
			let session = core::ptr::null_mut();
			lp.unclaimed_sessions
				.borrow_mut()
				.insert(session, UnclaimedSession::Open);
			lp.release_unclaimed_session(session);
			assert!(lp.unclaimed_sessions.borrow().is_empty(), "kept for another try");
			crate::finalizer::drain();
			let failures = host.take_failures().unwrap();
			assert_eq!(failures.len(), 1, "{failures:?}");
			assert_eq!(failures[0].operation, "host.release");
			lp.close();
		})
		.await;
}
