//! Publish a turn's transcript alongside the running agent.
use super::Feed;
use crate::bot::rooms::Rooms;
use std::future::Future;
use tokio::sync::Notify;

impl Feed {
	/// Run `run`, sending what the agent does as it does it. The pump ends
	/// once nothing is pending after the run ends, or after the call in flight
	/// once the feed stops, and it never delays the run.
	pub async fn pump<R: Rooms, T>(&self, rooms: &R, run: impl Future<Output = T>) -> T {
		self.over.set(false);
		let ended = Notify::new();
		let running = async {
			let out = run.await;
			self.over.set(true);
			ended.notify_one();
			self.news.notify_one();
			out
		};
		let (out, ()) = tokio::join!(running, self.drain(rooms, &ended));
		out
	}

	async fn drain<R: Rooms>(&self, rooms: &R, ended: &Notify) {
		while !self.over.get() && self.feeding() {
			self.retire_direct_offer(rooms);
			match self.next() {
				Some(mut change) => {
					self.publish_direct_question(rooms, &mut change, ended).await;
					if self.over.get() {
						// The close sends what the run left, after the reply.
						self.inner.borrow_mut().queue.push_front(change);
						return;
					}
					if !self.send_or_stop(rooms, &change).await {
						return;
					}
				}
				None => self.news.notified().await,
			}
		}
	}
}
