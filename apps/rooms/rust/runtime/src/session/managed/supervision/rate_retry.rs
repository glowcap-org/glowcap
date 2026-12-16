//! When a membership worker may try again. A refused attempt has no effect
//! to replay, so its worker waits within one finite `Window`. A change whose
//! outcome reads unknown is resent only on the room's own evidence, and
//! `Paced` keeps a growing gap after each such loss. Cancellation owns every
//! wait and no task or mutation is queued elsewhere.
use super::places::{Place, Places};
use rooms_application::admission::MAX_RETRY_DELAY_MS;
use rooms_glowcap::client::Deadline;
use std::rc::Rc;
use tokio::sync::watch;

fn identity_hash(identity: &str) -> u64 {
	identity
		.bytes()
		.fold(0u64, |hash, byte| hash.wrapping_mul(31).wrapping_add(u64::from(byte)))
}

/// A worker's share of the retry delay, so distinct workers spread their
/// attempts.
fn spread(identity: &str) -> u64 {
	identity_hash(identity) % 251
}

/// Mixes every bit of `value` into every bit of the result.
fn mix(mut value: u64) -> u64 {
	value ^= value >> 33;
	value = value.wrapping_mul(0xff51_afd7_ed55_8ccd);
	value ^ (value >> 33)
}

/// The delay before an attempt the peer advised `retry_ms` for.
fn retry_delay(retry_ms: u64, spread: u64) -> u64 {
	retry_ms.max(1000) + spread
}

#[derive(Default)]
pub(super) struct Window {
	started: Option<u64>,
	spread: u64,
}
impl Window {
	pub fn new(identity: &str) -> Self {
		Self {
			started: None,
			spread: spread(identity),
		}
	}
	pub fn delay(&mut self, retry_ms: u64, now: u64) -> Option<u64> {
		let started = *self.started.get_or_insert(now);
		let delay = retry_delay(retry_ms, self.spread);
		(now.saturating_sub(started).saturating_add(delay) <= 60_000).then_some(delay)
	}
	pub fn reset(&mut self) {
		self.started = None;
	}
}

/// Paces work that only evidence starts, such as a room's delivery. The gap
/// counts from the moment the last attempt's outcome read unknown, so a room
/// that stalls every attempt holds a request place only part of the time. It
/// doubles with each unknown outcome in a row, up to `MAX_RETRY_DELAY_MS`, and
/// an acknowledgment ends the run. Each gap adds up to half again, drawn from
/// the worker's identity and its count of losses, so rooms that stall on one
/// host fall out of step. An attempt also takes one of the session's
/// membership places, and evidence that finds them all held starts nothing.
/// Nothing here waits, so no attempt happens without new evidence.
pub(super) struct Paced {
	seed: u64,
	next: u64,
	/// Unknown outcomes since the last acknowledgment.
	unknown: u32,
	places: Rc<Places>,
}
impl Paced {
	pub fn new(identity: &str, places: Rc<Places>) -> Self {
		Self {
			seed: identity_hash(identity),
			next: 0,
			unknown: 0,
			places,
		}
	}
	/// The place an attempt that evidence arriving at `now` may start holds
	/// until its outcome settles.
	pub fn admits(&mut self, now: u64) -> Option<Place> {
		if now < self.next {
			return None;
		}
		let place = self.places.take()?;
		self.next = now.saturating_add(self.gap());
		Some(place)
	}
	/// The attempt's outcome read unknown at `now`, which starts the gap.
	pub fn released(&mut self, now: u64) {
		self.unknown = self.unknown.saturating_add(1);
		self.next = now.saturating_add(self.gap());
	}
	pub fn reset(&mut self) {
		self.next = 0;
		self.unknown = 0;
	}
	fn gap(&self) -> u64 {
		let doubled = 1000u64.checked_shl(self.unknown.saturating_sub(1)).unwrap_or(u64::MAX);
		let base = retry_delay(doubled.min(MAX_RETRY_DELAY_MS), 0);
		let draw = mix(self.seed.wrapping_mul(31).wrapping_add(u64::from(self.unknown)));
		base + base * (draw % 500) / 1000
	}
}

pub(super) async fn wait(platform: &impl Deadline, stopping: &mut watch::Receiver<bool>, delay: u64) -> bool {
	if *stopping.borrow() {
		return false;
	}
	tokio::select! {
		biased;
		_ = stopping.changed() => false,
		_ = platform.within(delay, core::future::pending::<()>()) => !*stopping.borrow(),
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	struct Platform;
	impl Deadline for Platform {
		fn monotonic_millis(&self) -> u64 {
			0
		}
		async fn within<T>(&self, ms: u64, work: impl core::future::Future<Output = T>) -> Option<T> {
			tokio::time::timeout(core::time::Duration::from_millis(ms), work)
				.await
				.ok()
		}
	}
	#[test]
	fn automatic_window_is_finite_and_distinct_workers_spread_attempts() {
		let advised_ms = 1000;
		let mut first = Window::new("membership-a");
		let mut second = Window::new("membership-b");
		assert_ne!(first.delay(advised_ms, 0), second.delay(advised_ms, 0));
		assert!(first.delay(advised_ms, 59_500).is_none());
		first.reset();
		assert!(first.delay(advised_ms, 59_500).is_some());
	}
	#[test]
	fn evidence_starts_an_attempt_once_the_gap_since_the_last_loss_passes() {
		let places: Rc<Places> = Rc::default();
		places.open();
		let mut paced = Paced::new("membership-a", places);
		assert!(paced.admits(0).is_some());
		assert!(
			paced.admits(999).is_none(),
			"a second delivery within the delay starts nothing"
		);
		// Each unknown outcome in a row doubles the gap, which counts from the
		// loss rather than from the send, and adds up to half again.
		let mut now = 20_000;
		for gap in [1_000, 2_000, 4_000, 8_000, 16_000, 32_000, 60_000, 60_000] {
			paced.released(now);
			assert!(
				paced.admits(now + gap - 1).is_none(),
				"the gap after a loss is at least {gap} ms"
			);
			assert!(paced.admits(now + gap * 3 / 2).is_some(), "and less than half again");
			now += gap * 3 / 2 + 20_000;
		}
		paced.released(now);
		paced.reset();
		assert!(
			paced.admits(now + 1).is_some(),
			"an acknowledgment frees the next attempt at once"
		);
		paced.released(now + 20_000);
		assert!(
			paced.admits(now + 21_500).is_some(),
			"and the next loss waits one retry delay"
		);
	}
	#[tokio::test]
	async fn cancellation_ends_the_only_wait_without_an_automatic_attempt() {
		let (stop, mut stopping) = watch::channel(false);
		let waiting = wait(&Platform, &mut stopping, 60_000);
		tokio::pin!(waiting);
		use core::{future::Future, task::Poll};
		assert!(
			core::future::poll_fn(|cx| Poll::Ready(waiting.as_mut().poll(cx)))
				.await
				.is_pending()
		);
		stop.send_replace(true);
		assert!(!waiting.await);
		assert!(!wait(&Platform, &mut stop.subscribe(), 1).await);
	}
	#[tokio::test]
	async fn elapsed_wait_only_returns_permission_to_the_existing_worker() {
		let (_stop, mut stopping) = watch::channel(false);
		assert!(wait(&Platform, &mut stopping, 1).await);
	}
}
