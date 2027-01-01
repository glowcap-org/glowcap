//! A session the Host ends because its input stayed refused for memory. The
//! binding follows the Host's deadline independently of the retry interval.
//! The tests run on Tokio's paused clock.
use super::ending_stream::{Ending, connect_ending};
use super::support::*;
use crate::execution::monotonic_ms;
use crate::{Argument, PendingWork};

const LAST: &str = "memory-wait";
const RETRY: Duration = Duration::from_millis(sys::HOST_MEMORY_RETRY_MS as u64);
const PATIENCE: Duration = Duration::from_secs(2);

/// Open a pair, then give the server the least limit it accepts, which
/// leaves it no room for new work, and the wait to keep.
async fn connected_without_room() -> (Host, Host, Ending) {
	let (server, client) = (Host::new_host(), Host::new_host());
	server.publish(LAST, || Box::new(|_, _| Ok("here".into()))).unwrap();
	client.publish("inbox", || Box::new(|_, _| Ok(Argument::Void))).unwrap();
	let ending = connect_ending(&client, &server, LAST).await;
	limit_to_current_use(&server);
	server.set_memory_patience(PATIENCE).unwrap();
	(server, client, ending)
}

pub(super) fn limit_to_current_use(server: &Host) {
	let least = core::num::NonZeroU64::new(server.least_memory_limit().unwrap()).unwrap();
	server.set_memory_limit(Some(least)).unwrap();
}

fn assert_ended_for_memory(ended: crate::Result<()>) {
	let error = ended.expect_err("the session ended cleanly");
	let abort = error.abort().expect("the ending carries its cause");
	assert!(abort.error_name.contains("OutOfMemory"), "{abort:?}");
}

#[tokio::test]
async fn shortening_a_wait_preserves_its_start_and_does_not_wake_retries() {
	LocalSet::new()
		.run_until(async {
			let (server, client, ending) = connected_without_room().await;
			// The first Host establishes the process clock's epoch. Pause
			// after that so the test's clock can never start behind it.
			tokio::time::pause();
			let began = tokio::time::Instant::now();
			let began_ms = monotonic_ms();
			let shared = server.shared();
			let retry = shared.next_tick();
			tokio::pin!(retry);
			let mut asking = Box::pin(ending.dialed.fetch(LAST));
			let patience = Duration::from_millis(100);
			let call = async {
				tokio::time::timeout(patience / 2, &mut asking).await.unwrap_err();
				assert_eq!(server.memory_standing().unwrap().sessions_held, 1);
				server.set_memory_patience(patience).unwrap();
				let (ended, asked) = tokio::join!(ending.accepted.ended(), &mut asking);
				assert_ended_for_memory(ended);
				assert!(asked.is_err(), "a Host without room served a call");
			};
			tokio::select! {
				biased;
				() = &mut retry => panic!("retry woke before the session ended at {:?}", began.elapsed()),
				() = call => {}
			}
			let resolution = Duration::from_millis(1);
			// The Host counts whole milliseconds from its own epoch. Two
			// readings can span 100 ticks in slightly less than 100 ms.
			let held = Duration::from_millis((monotonic_ms() - began_ms).try_into().unwrap());
			assert!((patience..=patience + resolution).contains(&held), "{held:?}");
			// The retry sleeps on Tokio's clock directly.
			retry.await;
			assert!(
				(RETRY..=RETRY + resolution).contains(&began.elapsed()),
				"{:?}",
				began.elapsed()
			);
			let standing = server.memory_standing().unwrap();
			let (whole, half) = (
				crate::machine_memory_share(100).unwrap().unwrap(),
				crate::machine_memory_share(50).unwrap().unwrap(),
			);
			assert!(whole != 0 && whole - half * 2 <= 1, "{whole} {half}");
			assert!(crate::machine_memory_share(0).is_err());
			assert!(standing.refusing && standing.sessions_ended == 1, "{standing:?}");
			drop(asking);
			server.close(PendingWork::Cancel).await.unwrap();
			client.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// The wait is measured while the drain that would act on it keeps failing,
/// so the first drain that works ends the session.
#[tokio::test(start_paused = true)]
async fn a_wait_that_runs_out_under_failing_drains_ends_the_session_at_the_first_that_works() {
	LocalSet::new()
		.run_until(async {
			let (server, client, ending) = connected_without_room().await;
			server.shared().kicks.starved.set(true);
			let mut asking = Box::pin(ending.dialed.fetch(LAST));
			tokio::time::timeout(PATIENCE * 2 + RETRY * 2, &mut asking)
				.await
				.expect_err("a Host without room served a call");
			assert!(ending.accepted.is_open(), "a failed drain ended the session");
			server.shared().kicks.starved.set(false);
			let mended = tokio::time::Instant::now();
			let (ended, asked) = tokio::join!(ending.accepted.ended(), &mut asking);
			assert_ended_for_memory(ended);
			assert!(asked.is_err(), "a Host without room served a call");
			assert!(mended.elapsed() <= RETRY * 2, "{:?}", mended.elapsed());
			drop(asking);
			server.close(PendingWork::Cancel).await.unwrap();
			client.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// A floor lets a session's call be read while the Host still refuses new
/// work, and a call that already waits is read when it is next offered.
#[tokio::test(start_paused = true)]
async fn a_floor_set_while_a_call_waits_lets_the_host_read_it() {
	LocalSet::new()
		.run_until(async {
			let (server, client, ending) = connected_without_room().await;
			// The least limit is all room for work that frees memory. A limit
			// larger by what the server holds refuses new work from exactly
			// that much, and has room under it for one call.
			let held = server.memory_allocated().unwrap();
			let tightest = server.memory_limit().unwrap().unwrap().get();
			server
				.set_memory_limit(core::num::NonZeroU64::new(tightest + held - 1))
				.unwrap();
			let mut asking = Box::pin(ending.dialed.fetch(LAST));
			tokio::time::timeout(RETRY * 4, &mut asking)
				.await
				.expect_err("a Host that refuses new work served a call");
			server.set_memory_session_floor(u32::MAX).unwrap();
			let asked = tokio::time::timeout(RETRY * 4, &mut asking)
				.await
				.expect("a call from a session under its floor still waits");
			assert!(asked.is_ok(), "the call of a session under its floor failed");
			assert!(ending.accepted.is_open(), "a session under its floor ended");
			drop(asking);
			server.close(PendingWork::Cancel).await.unwrap();
			client.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}
