//! A stream that ends while the session still holds received input fails its
//! serve loop after the teardown has run. The missed close deadline or the failed
//! read is the cause, and the Host's report of the input follows it.
use super::ending_stream::{End, Ending, connect_ending};
use super::support::*;

// Paused time runs the close deadline the queued replies wait out.
#[tokio::test(start_paused = true)]
async fn an_end_of_stream_that_discards_received_input_fails_serve_after_teardown() {
	LocalSet::new()
		.run_until(async {
			for (last_read, cause) in [(End::Stalled, sys::ERR_TIMEOUT), (End::Broken, sys::ERR_IO)] {
				let server = Host::new_host();
				let client = Host::new_host();
				// Any queued reply is at the high-water mark, so the first fetch
				// answered holds the ones behind it.
				server
					.set_session_limits(crate::SessionLimitOptions {
						outbound_high_water_bytes: 1,
						..Default::default()
					})
					.unwrap();
				let Ending {
					dialed,
					accepted,
					end,
					dropped,
					..
				} = connect_ending(&client, &server, "name-5").await;
				end.set(last_read);
				let fetches: Vec<_> = (0..6)
					.map(|index| {
						let dialed = Rc::clone(&dialed);
						tokio::task::spawn_local(async move { dialed.fetch(&format!("name-{index}")).await })
					})
					.collect();

				let failure = tokio::time::timeout(Duration::from_secs(30), accepted.serve())
					.await
					.expect("the discarded input must end the serve loop")
					.unwrap_err();
				assert_eq!(failure.code(), cause, "{failure}");
				let discarded = &failure.secondary_errors()[0];
				assert_eq!(discarded.code(), sys::ERR_SESSION, "{failure:?}");
				assert!(discarded.to_string().contains("ReceivedInputDiscarded"), "{failure:?}");
				// The rest of the teardown ran: later observers see the same
				// cause, and the transport closed.
				assert_eq!(accepted.closed().await.unwrap_err(), failure);
				tokio::time::timeout(Duration::from_secs(3), async {
					while !dropped.get() {
						tokio::task::yield_now().await;
					}
				})
				.await
				.expect("the serve loop left its transport open");

				// The Host retains the session's failure as its own close result.
				let _ = server.close(crate::PendingWork::Cancel).await;
				client.close(crate::PendingWork::Cancel).await.unwrap();
				for fetch in fetches {
					fetch.await.unwrap().unwrap_err();
				}
			}
		})
		.await;
}
