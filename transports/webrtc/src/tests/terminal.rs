//! Terminal channel state: a close or failure is published once, and the first
//! cause decides the open and read results.

use super::*;

fn open_peer(id: usize) -> Arc<PeerShared> {
	let shared = test_shared(id);
	shared.open.lock().unwrap().open = true;
	shared
}

#[test]
fn terminal_event_is_published_exactly_once_even_after_a_drain() {
	let shared = test_shared(7);
	let readiness = shared.endpoint.readiness.open().unwrap();

	publish_peer_closed(&shared);
	let events = drain_records(readiness, 1);
	assert_eq!(events.len(), 1);
	assert_eq!(events[0].subject, 7);
	assert_eq!(events[0].events, EV_CLOSED);

	publish_peer_closed(&shared);
	assert!(drain_records(readiness, 1).is_empty());
	assert!(shared.inbound.lock().unwrap().closed);
	assert!(shared.open.lock().unwrap().closed);
	assert!(shared.outbound.lock().unwrap().closed);
}

#[test]
fn a_partner_that_ends_the_channel_leaves_its_last_packets_readable() {
	let shared = open_peer(7);
	let readiness = shared.endpoint.readiness.open().unwrap();
	shared.inbound.lock().unwrap().push(BytesMut::from(&b"last"[..]));

	publish_partner_ended(&shared);
	let events = drain_records(readiness, 1);
	assert_eq!(events.len(), 1);
	assert_eq!(events[0].events, EV_READABLE | EV_CLOSED);

	let mut state = shared.inbound.lock().unwrap();
	let mut dest = [std::mem::MaybeUninit::<u8>::uninit(); 8];
	assert_eq!(take_inbound_packet(&mut state, &mut dest), 4);
	assert!(state.packets.is_empty());
	assert_eq!(terminal_read_result(&state), 0);
	drop(state);

	// A local close after it publishes nothing more.
	publish_peer_closed(&shared);
	assert!(drain_records(readiness, 1).is_empty());
}

#[test]
fn failed_terminal_state_is_not_reported_as_clean_eof() {
	let shared = open_peer(7);

	publish_peer_failed(&shared);
	let state = shared.inbound.lock().unwrap();
	assert!(state.closed);
	assert!(state.failed);
	assert!(state.packets.is_empty());
	assert_eq!(terminal_read_result(&state), ERR as isize);
}

#[test]
fn a_send_lost_during_orderly_close_fails_endpoint_release() {
	let shared = open_peer(7);
	assert_eq!(enqueue_outbound(&mut shared.outbound.lock().unwrap(), b"last"), 4);
	publish_peer_closed(&shared);
	send_failed(&shared);
	assert!(shared.endpoint.close_tasks.wait().is_err());
	assert_eq!(open_result(&shared.open.lock().unwrap()), CLOSED);
	assert!(shared.outbound.lock().unwrap().packets.is_empty());
}

#[test]
fn first_terminal_cause_wins_open_and_read_results() {
	let clean_first = open_peer(7);
	publish_peer_closed(&clean_first);
	publish_peer_failed(&clean_first);
	{
		let gate = clean_first.open.lock().unwrap();
		assert!(gate.closed);
		assert!(!gate.failed);
	}
	assert_eq!(terminal_read_result(&clean_first.inbound.lock().unwrap()), 0);

	let failed_first = open_peer(8);
	publish_peer_failed(&failed_first);
	publish_peer_closed(&failed_first);
	{
		let gate = failed_first.open.lock().unwrap();
		assert!(gate.closed);
		assert!(gate.failed);
	}
	assert_eq!(
		terminal_read_result(&failed_first.inbound.lock().unwrap()),
		ERR as isize
	);
}

#[test]
fn a_send_on_an_ended_channel_names_its_ending() {
	let closed = open_peer(9);
	publish_peer_closed(&closed);
	assert_eq!(try_send(&closed, b"late"), CLOSED as isize);

	let failed = open_peer(10);
	publish_peer_failed(&failed);
	assert_eq!(try_send(&failed, b"late"), ERR as isize);

	let opening = test_shared(11);
	assert_eq!(try_send(&opening, b"early"), WOULD_BLOCK as isize);
}

#[test]
fn open_check_distinguishes_clean_close_from_failed_setup() {
	assert_eq!(open_result(&OpenGate::default()), WOULD_BLOCK);
	assert_eq!(
		open_result(&OpenGate {
			open: true,
			..Default::default()
		}),
		OK
	);
	assert_eq!(
		open_result(&OpenGate {
			closed: true,
			..Default::default()
		}),
		CLOSED
	);
	assert_eq!(
		open_result(&OpenGate {
			closed: true,
			failed: true,
			..Default::default()
		}),
		ERR
	);
}

#[test]
fn silent_accept_wakes_only_the_driver_and_close_disarms_its_timer() {
	let shared = test_shared(8);
	let driver = shared.endpoint.driver_readiness.open().unwrap();
	let manual = shared.endpoint.readiness.open().unwrap();
	assert_eq!(arm_accept(&shared, 0), OK);
	let until = std::time::Instant::now() + Duration::from_secs(5);
	while driver.pending_len() == 0 {
		assert!(std::time::Instant::now() < until, "missing accept deadline");
		std::thread::sleep(Duration::from_millis(1));
	}
	let events = drain_records(driver, 1);
	assert_eq!(events[0].subject, 8);
	assert_eq!(events[0].events, EV_ACCEPT_EXPIRED);
	assert_eq!(manual.pending_len(), 0);
	assert_eq!(open_result(&shared.open.lock().unwrap()), ERR);
	publish_peer_closed(&shared);
	assert_eq!(driver.pending_len(), 0);
	assert!(shared.open.lock().unwrap().accept_timer.is_none());
	let open = open_peer(9);
	assert_eq!(arm_accept(&open, 0), OK);
	expire_accept(&open);
	assert_eq!(open_result(&open.open.lock().unwrap()), OK);
	assert!(open.open.lock().unwrap().accept_timer.is_none());
}

#[test]
fn only_an_interrupted_signaling_step_retires_the_peer() {
	let side = Side::new(0, 1);
	let shared = side.shared();
	let readiness = shared.endpoint.readiness.open().unwrap();
	assert_eq!(signaling::finish_step::<(), _>(shared, Some(Err(()))), Err(ERR));
	assert!(!shared.open.lock().unwrap().closed);
	assert_eq!(signaling::finish_step::<(), ()>(shared, None), Err(SIGNAL_TIMEOUT));
	assert!(shared.open.lock().unwrap().closed);
	let events = drain_records(readiness, 1);
	assert_eq!(events.len(), 1);
	assert_eq!(events[0].events, EV_CLOSED);
	let ice = br#"{"candidate":"candidate:1 1 udp 100 127.0.0.1 9000 typ host"}"#;
	// SAFETY: the side owns a live handle, and ice is readable for the call.
	let result =
		unsafe { glowcap_webrtc_sidecar_peer_add_remote_candidate(side.peer.as_ptr(), ice.as_ptr(), ice.len()) };
	assert_eq!(side.free(), OK);
	assert_eq!(result, CLOSED);
}
