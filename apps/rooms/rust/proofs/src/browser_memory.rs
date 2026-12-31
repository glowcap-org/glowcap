//! Chromium execution evidence for a limited Rooms Host. The core's memory
//! laws own the bound; this witness owns browser scheduling, held callers and
//! recovery over real RTCDataChannels. It does not measure a tab's total heap.
use futures_util::future::{Either, join_all, select};
use gloo_timers::future::TimeoutFuture;
use glowcap::{Argument, Host, Ref, Session};
use std::{cell::Cell, num::NonZeroU64, rc::Rc};

const CALLS: usize = 64;
const PAYLOAD_BYTES: usize = 4096;

pub(super) async fn exercise(host: &Host, sending: &Session, receiving: &Session, echo: &Ref) -> String {
	let original = host
		.memory_limit()
		.unwrap()
		.expect("Rooms installs a browser memory limit");
	// At the least limit, releasing an earlier answer cannot bring this
	// Host back under its soft mark while the calls are in flight.
	let tight = host.least_memory_limit().unwrap();
	assert!(tight < original.get(), "the scenario must lower the shipped budget");
	assert!(
		tight <= 32 * 1024 * 1024,
		"the browser witness must stay small: {tight}"
	);
	host.set_memory_limit(NonZeroU64::new(tight)).unwrap();
	let before = host.memory_standing().unwrap();
	assert!(before.refusing, "the least limit must hold new work");

	// Finite ordinary calls: 256 KiB of payload is below the browser adapter's
	// 1 MiB queue. Every caller gets an observer before the browser can deliver
	// replies, and each index must come back exactly once after room returns.
	let completed = Rc::new(Cell::new(0));
	let calls = (0..CALLS).map(|index| {
		let completed = Rc::clone(&completed);
		let call = sending.send(
			echo,
			"memory-recovery",
			&[
				Argument::Integer(index as i64),
				Argument::Bytes(vec![0x5a; PAYLOAD_BYTES]),
			],
		);
		async move {
			let result = call.await;
			completed.set(completed.get() + 1);
			result
		}
	});
	let observe = async {
		let mut peak = host.memory_allocated().unwrap();
		let mut held = 0;
		let mut held_readings = 0;
		// Browser timers keep the event loop running while calls stay held.
		// Sampling is diagnostic evidence; the allocator owns the hard bound.
		for _ in 0..250 {
			TimeoutFuture::new(4).await;
			peak = peak.max(host.memory_allocated().unwrap());
			assert!(peak <= tight, "Host allocated {peak} above its limit {tight}");
			let standing = host.memory_standing().unwrap();
			held = held.max(standing.sessions_held);
			assert_eq!(completed.get(), 0, "a held caller completed before memory returned");
			assert_eq!(standing.sessions_ended, before.sessions_ended);
			assert!(
				sending.is_open() && receiving.is_open(),
				"bounded browser traffic closed a session"
			);
			if standing.sessions_held > 0 {
				held_readings += 1;
				if held_readings == 25 {
					break;
				}
			}
		}
		assert_eq!(held_readings, 25, "the browser did not sustain Host memory pressure");
		(peak, held)
	};
	let (peak, held, pending) = match select(Box::pin(join_all(calls)), Box::pin(observe)).await {
		Either::Left(_) => panic!("calls completed while their Host refused new work"),
		Either::Right(((peak, held), pending)) => (peak, held, pending),
	};

	// Give this session room inside the same budget. The binding must
	// deliver every held call without replaying it or reconnecting.
	host.set_memory_session_floor(1024 * 1024).unwrap();
	let replies = pending.await;
	assert_eq!(replies.len(), CALLS);
	for (index, reply) in replies.into_iter().enumerate() {
		assert_eq!(
			reply.unwrap(),
			Argument::List(vec![
				Argument::Integer(index as i64),
				Argument::Bytes(vec![0x5a; PAYLOAD_BYTES])
			]),
			"held call {index} lost its exact reply"
		);
	}
	assert_eq!(
		sending.send(echo, "after-recovery", &[]).await.unwrap(),
		Argument::List(Vec::new())
	);
	assert_eq!(host.memory_limit().unwrap(), NonZeroU64::new(tight));
	assert_eq!(host.memory_standing().unwrap().sessions_held, 0);
	host.set_memory_session_floor(0).unwrap();
	host.set_memory_limit(Some(original)).unwrap();
	let after = host.memory_standing().unwrap();
	assert!(
		!after.refusing && after.sessions_held == 0,
		"recovered Host still holds input: {after:?}"
	);
	assert_eq!(after.sessions_ended, before.sessions_ended);
	assert_eq!(after.sessions_refused, before.sessions_refused);
	assert!(sending.is_open() && receiving.is_open());
	assert!(
		host.take_failures().unwrap().is_empty(),
		"browser pressure hid a callerless failure"
	);
	serde_json::json!({
		"calls": CALLS,
		"payloadBytes": CALLS * PAYLOAD_BYTES,
		"limitBytes": tight,
		"observedPeakHostBytes": peak,
		"sessionsHeld": held,
		"sessionsEnded": after.sessions_ended - before.sessions_ended,
		"recovered": true,
	})
	.to_string()
}
