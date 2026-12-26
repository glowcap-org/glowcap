//! What a session does when the Host has no memory for the bytes its reader
//! feeds. The Host took none of them, so the reader keeps them and feeds them
//! again. The tests run on Tokio's paused clock.
use std::sync::Arc;

use super::ending_stream::{End, Ending, connect_ending};
use super::session_end::Short;
use super::support::*;
use crate::{HostOptions, PendingWork};

const LAST: &str = "refused-feed";
const RETRY: Duration = Duration::from_millis(sys::HOST_MEMORY_RETRY_MS as u64);

struct Starving {
	server: Host,
	client: Host,
	ending: Ending,
	/// How many allocations the server's Host has left.
	left: Arc<AtomicUsize>,
	runs: Rc<Cell<usize>>,
	call: tokio::task::JoinHandle<crate::Result<crate::Argument>>,
}

/// Call an object of a Host that has just run out of memory, and wait out
/// several of its tries.
async fn starve() -> Starving {
	let left = Arc::new(AtomicUsize::new(usize::MAX));
	let context = crate::Context::with_allocator(Box::new(Short(Arc::clone(&left)))).unwrap();
	let server = Host::new_in(&context, HostOptions::default()).unwrap();
	let client = Host::new_host();
	let runs = Rc::new(Cell::new(0));
	let counted = Rc::clone(&runs);
	server
		.publish("count", move || {
			Box::new(move |_, _| {
				counted.set(counted.get() + 1);
				Ok("here".into())
			})
		})
		.unwrap();
	let ending = connect_ending(&client, &server, LAST).await;
	let count = ending.dialed.fetch("count").await.unwrap();
	tokio::time::sleep(RETRY * 2).await;
	left.store(0, Ordering::Relaxed);
	ending.end.set(End::Together);
	let dialed = Rc::clone(&ending.dialed);
	let call = tokio::task::spawn_local(async move { dialed.send(&count, LAST, &[]).await });
	tokio::time::sleep(RETRY * 3 + RETRY / 2).await;
	assert_eq!(runs.get(), 0, "the Host ran a call it had no memory for");
	Starving {
		server,
		client,
		ending,
		left,
		runs,
		call,
	}
}

/// Memory comes back, and the call runs once, within one interval.
#[tokio::test(start_paused = true)]
async fn bytes_without_memory_are_fed_again() {
	LocalSet::new()
		.run_until(async {
			let starving = starve().await;
			let accepted = &starving.ending.accepted;
			assert_eq!(accepted.shared.terminal_result(), Ok(()), "a feed without memory");
			assert!(accepted.is_open());
			starving.left.store(usize::MAX, Ordering::Relaxed);
			let answer = tokio::time::timeout(RETRY + RETRY / 2, starving.call)
				.await
				.expect("the bytes were never fed again");
			assert_eq!(answer.unwrap().unwrap(), "here".into());
			assert_eq!(starving.runs.get(), 1);
			starving.server.close(PendingWork::Cancel).await.unwrap();
			starving.client.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// The Host stays without memory, and a close still ends the wait.
#[tokio::test(start_paused = true)]
async fn a_close_ends_the_wait_for_memory() {
	LocalSet::new()
		.run_until(async {
			for whole_host in [false, true] {
				let starving = starve().await;
				let accepted = &starving.ending.accepted;
				let serving = accepted.serve();
				let closing = async {
					if whole_host {
						starving.server.close(PendingWork::Cancel).await.unwrap();
					} else {
						accepted.close(PendingWork::Cancel).await.unwrap();
					}
					// A Host without memory may retain what its drains met.
					let _ = serving.await;
				};
				tokio::time::timeout(Duration::from_secs(8), closing)
					.await
					.unwrap_or_else(|_| panic!("the reader outlived the close (whole Host: {whole_host})"));
				assert!(accepted.shared.released.get());
				assert_eq!(starving.runs.get(), 0);
				starving.left.store(usize::MAX, Ordering::Relaxed);
				starving.call.await.unwrap().unwrap_err();
				starving.server.close(PendingWork::Cancel).await.unwrap();
				starving.client.close(PendingWork::Cancel).await.unwrap();
			}
		})
		.await;
}
