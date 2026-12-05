//! What the serving loop waits on between its steps: the bot's stop, a
//! halt, a check-in to admit, a turn that ended, a steering line's saved
//! files, the end of a hold, or the session's next events.
use super::*;

pub(super) enum Woke {
	CheckIn(crate::bot::reminders::CheckIn),
	Stop,
	Turn(Ended),
	/// A steering line's files are saved.
	Fetched((crate::bot::classify::Seq, Vec<crate::bot::inbox::Fetched>)),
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
		let env = self.env;
		let reading = read::wanted(self.lanes.waiting(), env.facts.borrow().access, self.held.is_some());
		let after = self.read.cursor.clone();
		let began = env.access_changes.get();
		let held_until = self.held.as_ref().map(|(until, _)| *until);
		let fetch_pending = self.fetching.is_some();
		let fetching = &mut self.fetching;
		let woke = tokio::select! {
			biased;
			() = stopping(shutdown) => Woke::Stop,
			() = env.halted.notified() => Woke::Halted,
			Some(check) = checkins.recv() => Woke::CheckIn(check),
			Some(ended) = self.turns.next(), if !self.turns.is_empty() => Woke::Turn(ended),
			Some(fetched) = async {
				match fetching.as_mut() {
					Some(fetch) => Some(fetch.await),
					None => None,
				}
			}, if fetch_pending => Woke::Fetched(fetched),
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
}
