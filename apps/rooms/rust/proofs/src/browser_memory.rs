//! Hold a burst of calls over a real browser channel, then serve every
//! call under the same Host limit. The browser has its own memory budget.
use futures_util::future::join_all;
use gloo_timers::future::TimeoutFuture;
use glowcap::{Argument, Host, Ref, Session};
use std::{cell::Cell, num::NonZeroU64};

const CALLS: usize = 64;
const PAYLOAD_BYTES: usize = 4096;

pub(super) fn host() -> Host {
	let host = Host::with_options(rooms_glowcap::host_options()).unwrap();
	rooms_glowcap::MemoryCeiling::default()
		.start(&host, rooms_glowcap::Service::Browser)
		.unwrap();
	host
}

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
	let released = Cell::new(false);
	let calls = (0..CALLS).map(|index| {
		let released = &released;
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
			assert!(released.get(), "a caller completed before the floor changed");
			result
		}
	});
	let allow_calls = async {
		let mut peak = host.memory_allocated().unwrap();
		// Yield to the browser between readings. Require a continuous
		// hold and bound how long discovery of the first offer can take.
		let mut held_readings = 0;
		for _ in 0..250 {
			TimeoutFuture::new(4).await;
			peak = peak.max(host.memory_allocated().unwrap());
			assert!(peak <= tight, "Host allocated {peak} above its limit {tight}");
			let standing = host.memory_standing().unwrap();
			assert_eq!(standing.sessions_ended, before.sessions_ended);
			assert!(sending.is_open() && receiving.is_open());
			if standing.sessions_held != 0 {
				held_readings += 1;
				if held_readings == 25 {
					break;
				}
			} else {
				assert_eq!(held_readings, 0, "the Host dropped a held call");
			}
		}
		assert_eq!(held_readings, 25, "the Host never held the burst");
		host.set_memory_session_floor(1024 * 1024).unwrap();
		released.set(true);
		peak
	};
	let (replies, peak) = tokio::join!(join_all(calls), allow_calls);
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
	})
	.to_string()
}
