//! A reply's deadline: the configured wait, counted from the agent's last
//! sign of work. An agent that keeps working is never stopped by it, and one
//! that goes silent is stopped after the wait.
use std::{cell::Cell, rc::Rc, time::Duration};
use tokio::time::Instant;

/// One reply's deadline, shared by every run of the reply and by the turn
/// file that tells a verb when it passes.
#[derive(Clone, Debug)]
pub struct Deadline {
	wait: Duration,
	ends: Rc<Cell<Instant>>,
	/// Where the deadline stood when it was last recorded.
	recorded: Rc<Cell<Instant>>,
}

impl Deadline {
	/// A deadline that passes `wait` from now unless the agent shows work.
	pub fn starting(wait: Duration) -> Self {
		let ends = Instant::now() + wait;
		Self {
			wait,
			ends: Rc::new(Cell::new(ends)),
			recorded: Rc::new(Cell::new(ends)),
		}
	}

	/// When the deadline passes, as things stand.
	pub fn ends(&self) -> Instant {
		self.ends.get()
	}

	/// How long is left before the deadline passes.
	pub fn left(&self) -> Duration {
		self.ends().saturating_duration_since(Instant::now())
	}

	/// The agent showed work now, or became free to, so the wait starts again.
	pub fn heard(&self) {
		self.ends.set(Instant::now() + self.wait);
	}

	/// How far a record of this deadline runs ahead of it. A record renewed
	/// once per this much movement never reads as passed while the deadline
	/// has not, and costs one write per eighth of the wait at most.
	fn record_lead(&self) -> Duration {
		self.wait / 8
	}

	/// How long from now a record of this deadline should say it passes.
	pub fn record(&self) -> Duration {
		self.recorded.set(self.ends());
		self.left() + self.record_lead()
	}

	/// [`Self::record`], once the deadline has moved far enough from the
	/// last record to need a new one.
	pub fn record_if_moved(&self) -> Option<Duration> {
		(self.ends().saturating_duration_since(self.recorded.get()) >= self.record_lead()).then(|| self.record())
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[tokio::test(start_paused = true)]
	async fn work_restarts_the_wait_and_silence_spends_it() {
		let deadline = Deadline::starting(Duration::from_secs(10));
		let began = Instant::now();
		tokio::time::advance(Duration::from_secs(8)).await;
		assert_eq!(deadline.left(), Duration::from_secs(2));
		deadline.heard();
		assert_eq!(deadline.ends(), began + Duration::from_secs(18));
		tokio::time::advance(Duration::from_secs(10)).await;
		assert_eq!(deadline.left(), Duration::ZERO);
	}

	/// A record is renewed once per eighth of the wait the deadline moves,
	/// and until then it still passes after the deadline does.
	#[tokio::test(start_paused = true)]
	async fn a_record_stays_ahead_of_the_deadline_it_follows() {
		let deadline = Deadline::starting(Duration::from_secs(80));
		let mut passes = Instant::now() + deadline.record();
		for _ in 0..40 {
			tokio::time::advance(Duration::from_secs(3)).await;
			deadline.heard();
			if let Some(left) = deadline.record_if_moved() {
				passes = Instant::now() + left;
			}
			assert!(passes >= deadline.ends(), "the record passed before the deadline");
			assert!(
				passes <= deadline.ends() + Duration::from_secs(20),
				"the record ran far ahead"
			);
		}
		assert_eq!(
			deadline.record_if_moved(),
			None,
			"an unmoved deadline was recorded again"
		);
	}
}
