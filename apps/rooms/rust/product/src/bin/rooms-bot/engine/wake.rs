//! What the serving loop waits on between its steps: the bot's stop, a
//! halt, a check-in to admit, a turn that ended, a steering line's saved
//! files or a removed inbox, the end of a hold, or the session's next
//! events. At its end it waits for its turns, transcript closes, and fetches.
use super::*;

pub(super) enum Woke {
	CheckIn(crate::bot::reminders::CheckIn),
	Stop,
	Turn(Ended),
	Finalized,
	/// A steering line's files are fetched.
	Fetched(intake::Fetch),
	/// A finished turn's inbox was removed after its writes.
	Removed,
	/// The access stopped serving, so what is thinking ends.
	Halted,
	Read(Result<crate::bot::rooms::Batch, RoomsError>),
	Held,
}

impl<R: Rooms> Loop<'_, R> {
	/// Wait for the next thing the loop acts on, and say how many access
	/// changes had happened when a read in it began, so a read that began
	/// before a send found the access stopped does not open it again.
	pub(super) async fn wake(
		&mut self,
		shutdown: &mut watch::Receiver<bool>,
		checkins: &mut tokio::sync::mpsc::Receiver<crate::bot::reminders::CheckIn>,
		pace: &ReadPace,
	) -> (Woke, u64) {
		self.take_removals();
		let env = self.env;
		let reading = read::wanted(self.lanes.waiting(), env.facts.borrow().access, self.held.is_some());
		let after = self.read.cursor.clone();
		let began = env.access_changes.get();
		let held_until = self.held.as_ref().map(|(until, _)| *until);
		let woke = tokio::select! {
			biased;
			() = stopping(shutdown) => Woke::Stop,
			() = env.halted.notified() => Woke::Halted,
			Some(()) = self.finalizing.next(), if !self.finalizing.is_empty() => Woke::Finalized,
			Some(check) = checkins.recv() => Woke::CheckIn(check),
			Some(ended) = self.turns.next(), if !self.turns.is_empty() => Woke::Turn(ended),
			Some(fetched) = self.fetching.next(), if !self.fetching.is_empty() => fetched.map_or(Woke::Removed, Woke::Fetched),
			() = sleep_until(held_until.unwrap_or_else(Instant::now)), if held_until.is_some() => Woke::Held,
			read = async {
				sleep_until(pace.read_at).await;
				timeout(READ_DEADLINE, env.rooms.events(&after, if pace.failing { Wait::Poll } else { Wait::Hold })).await
			}, if reading => Woke::Read(read.unwrap_or_else(|_| {
				Err(RoomsError::new(RoomsErrorKind::Unreachable, "a read of events did not finish in time"))
			})),
		};
		(woke, began)
	}

	/// Each inbox removal asked for since the last wait, as a future in
	/// `fetching`, which waits for the writes in flight there.
	fn take_removals(&mut self) {
		let store = self.env.store;
		for (stem, turn) in store.removals() {
			let mut stop = self.stop.clone();
			self.fetching.push(Box::pin(async move {
				crate::bot::inbox::remove_after_writes(store, &stem, turn, stopping(&mut stop)).await;
				None
			}));
		}
	}

	/// End the loop: stop every stage and every fetch, and wait for them so
	/// no harness outlives the bot and no write is cut, but not forever.
	/// Dropping a stage ends its group, which does not reach the agent's tool
	/// commands (`group.rs`). A steering line whose fetch ends here keeps its
	/// waiting turn, which the next start runs.
	pub(super) async fn drain(&mut self, stop: &watch::Sender<bool>) {
		stop.send_replace(true);
		self.halt_thinking();
		let drained = timeout(STOP_GRACE, async {
			loop {
				self.take_removals();
				tokio::select! {
					Some(ended) = self.turns.next(), if !self.turns.is_empty() => self.ended(ended),
					Some(()) = self.finalizing.next(), if !self.finalizing.is_empty() => {}
					Some(_) = self.fetching.next(), if !self.fetching.is_empty() => {}
					else => break,
				}
			}
		})
		.await;
		if drained.is_err() {
			self.env
				.store
				.log("running turns, transcript closes, and fetches did not stop in time and were ended");
		}
		// What the grace cut drops with the process, which is ending. A write
		// cut between its steps leaves a hidden sibling in its turn's inbox,
		// which the next start's `inbox::sweep` removes. A file such a write
		// linked but never listed stays in that turn's inbox while the turn is
		// open: it is a file a member sent to that turn.
		self.publish();
	}
}

#[cfg(test)]
#[cfg(feature = "test-support")]
mod tests;
