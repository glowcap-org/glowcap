//! Input behind a session's outbound limit is held in the Host. The writer
//! makes room by taking a frame, and the held input runs without waiting for
//! the partner to read that frame.
use super::ending_stream::{End, connect_ending};
use super::support::*;

/// The text of the last frame the partner sends.
const LAST: &str = "held-last";

/// The bytes of a reply that alone takes a limited session past its limit.
const REPLY: usize = 2048;

fn limited_host() -> Host {
	let host = Host::new_host();
	host.set_session_limits(crate::SessionLimitOptions {
		outbound_high_water_bytes: REPLY / 2,
		..Default::default()
	})
	.unwrap();
	host
}

/// The reply to call number `run`.
fn numbered(run: usize) -> String {
	format!("{run:0REPLY$}")
}

#[tokio::test(start_paused = true)]
async fn a_held_call_runs_before_the_partner_reads_and_its_reply_arrives() {
	LocalSet::new()
		.run_until(async {
			let (server, client) = (limited_host(), Host::new_host());
			let runs = Rc::new(Cell::new(0));
			let counted = Rc::clone(&runs);
			server
				.publish("count", move || {
					let runs = Rc::clone(&counted);
					Box::new(move |_, _| {
						runs.set(runs.get() + 1);
						Ok(numbered(runs.get()).into())
					})
				})
				.unwrap();
			let ending = connect_ending(&client, &server, LAST).await;
			let count = ending.dialed.fetch("count").await.unwrap();
			ending.end.set(End::Unread);
			// One read carries every call, and each reply reaches the limit.
			let first = ending.dialed.send(&count, "first", &[]);
			let second = ending.dialed.send(&count, "second", &[]);
			let last = ending.dialed.send(&count, LAST, &[]);
			tokio::time::sleep(Duration::from_secs(1)).await;
			assert_eq!(runs.get(), 2, "the first reply's take makes room for one call");
			ending.read_again();
			let replies = async { tokio::join!(first, second, last) };
			let (first, second, last) = tokio::time::timeout(Duration::from_secs(1), replies)
				.await
				.expect("a held call never ran");
			assert_eq!(first.unwrap(), numbered(1).into());
			assert_eq!(second.unwrap(), numbered(2).into());
			assert_eq!(last.unwrap(), numbered(3).into());
			assert_eq!(runs.get(), 3);
			server.close(crate::PendingWork::Cancel).await.unwrap();
			client.close(crate::PendingWork::Cancel).await.unwrap();
		})
		.await;
}

/// The reply to the partner's call fills the queue ahead of the partner's
/// answer, and the partner never reads that reply.
#[tokio::test(start_paused = true)]
async fn a_held_answer_settles_while_the_partner_reads_nothing() {
	LocalSet::new()
		.run_until(async {
			let (server, client) = (limited_host(), Host::new_host());
			server
				.publish("fill", || Box::new(|_, _| Ok("f".repeat(REPLY).into())))
				.unwrap();
			let (asked, mut answers) = tokio::sync::mpsc::channel(1);
			let deferrer = client.clone();
			client
				.publish("ask", move || {
					let (deferrer, asked) = (deferrer.clone(), asked.clone());
					Box::new(move |_, _| {
						let answer = deferrer.defer_turn().map_err(|error| error.to_string())?;
						asked.try_send(answer).map_err(|error| error.to_string())?;
						Ok(crate::Argument::Void)
					})
				})
				.unwrap();
			let ending = connect_ending(&client, &server, LAST).await;
			let fill = ending.dialed.fetch("fill").await.unwrap();
			let ask = ending.accepted.fetch("ask").await.unwrap();
			let asking = ending.accepted.send(&ask, "ask", &[]);
			let mut answer = answers.recv().await.unwrap();
			ending.end.set(End::Unread);
			let mut filling = std::pin::pin!(ending.dialed.send(&fill, "fill", &[]).into_future());
			answer.fulfill(&LAST.into()).unwrap();
			tokio::select! {
				biased;
				reply = &mut filling => panic!("the partner read the reply: {reply:?}"),
				answered = tokio::time::timeout(Duration::from_secs(1), asking) => {
					let answered = answered.expect("the answer waited for the partner to read");
					assert_eq!(answered.unwrap(), LAST.into());
				}
			}
			// The unread reply misses the close deadline, which other tests cover.
			let _ = server.close(crate::PendingWork::Cancel).await;
			client.close(crate::PendingWork::Cancel).await.unwrap();
		})
		.await;
}
