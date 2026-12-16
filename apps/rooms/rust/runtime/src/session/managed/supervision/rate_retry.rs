//! When a membership worker may try again. A refused attempt has no effect
//! to replay, so its worker waits within one finite `Window`. A change whose
//! outcome reads unknown is resent only on the room's own evidence, and
//! `Paced` keeps a growing gap after each such loss. Cancellation owns every
//! wait and no task or mutation is queued elsewhere.
use rooms_application::admission::MAX_RETRY_DELAY_MS;
use rooms_glowcap::client::Deadline;
use tokio::sync::watch;

/// A worker's share of the retry delay, so distinct workers spread their
/// attempts.
fn spread(identity: &str) -> u64 {
	identity
		.bytes()
		.fold(0u64, |hash, byte| hash.wrapping_mul(31).wrapping_add(u64::from(byte)))
		% 251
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
/// an acknowledgment ends the run. Nothing here waits, so no attempt happens
/// without new evidence.
pub(super) struct Paced {
	spread: u64,
	next: u64,
	/// Unknown outcomes since the last acknowledgment.
	unknown: u32,
}
impl Paced {
	pub fn new(identity: &str) -> Self {
		Self {
			spread: spread(identity),
			next: 0,
			unknown: 0,
		}
	}
	/// Whether evidence arriving at `now` may start an attempt.
	pub fn admits(&mut self, now: u64) -> bool {
		if now < self.next {
			return false;
		}
		self.next = now.saturating_add(self.gap());
		true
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
		retry_delay(doubled.min(MAX_RETRY_DELAY_MS), self.spread)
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
		let advice = 1000;
		let mut first = Window::new("membership-a");
		let mut second = Window::new("membership-b");
		assert_ne!(first.delay(advice, 0), second.delay(advice, 0));
		assert!(first.delay(advice, 59_500).is_none());
		first.reset();
		assert!(first.delay(advice, 59_500).is_some());
	}
	#[test]
	fn evidence_starts_an_attempt_once_the_gap_since_the_last_loss_passes() {
		let mut paced = Paced::new("membership-a");
		assert!(paced.admits(0));
		assert!(!paced.admits(999), "a second delivery within the delay starts nothing");
		// Each unknown outcome in a row doubles the gap, which counts from the
		// loss rather than from the send.
		let mut now = 20_000;
		for gap in [1_000, 2_000, 4_000, 8_000, 16_000, 32_000, 60_000, 60_000] {
			paced.released(now);
			assert!(!paced.admits(now + gap - 1), "the gap after a loss is {gap} ms");
			assert!(paced.admits(now + gap + 250));
			now += gap + 20_250;
		}
		paced.released(now);
		paced.reset();
		assert!(
			paced.admits(now + 1),
			"an acknowledgment frees the next attempt at once"
		);
		paced.released(now + 20_000);
		assert!(paced.admits(now + 21_250), "and the next loss waits one retry delay");
	}
	/// Eight rooms that each deliver every 100 ms and stall every change for
	/// 20 s, longer than a room request may wait, before its outcome reads
	/// unknown. The session holds eight request places, so a post is refused
	/// only while all eight rooms hold one.
	#[test]
	fn eight_rooms_stalling_every_resend_leave_posts_admitted_most_of_the_time() {
		const STALL_MS: u64 = 20_000;
		const PLACES: usize = 8;
		let mut rooms: Vec<(Paced, Option<u64>)> = (0..PLACES)
			.map(|room| (Paced::new(&format!("room-{room}")), Some(STALL_MS)))
			.collect();
		let (mut admitted, mut admitted_late, mut ticks, mut late) = (0u64, 0u64, 0u64, 0u64);
		let mut now = 0;
		while now < 3_600_000 {
			now += 100;
			for (paced, held) in &mut rooms {
				match held {
					Some(until) if now >= *until => {
						paced.released(now);
						*held = None;
					}
					Some(_) => {}
					None if paced.admits(now) => *held = Some(now + STALL_MS),
					None => {}
				}
			}
			let free = rooms.iter().any(|(_, held)| held.is_none());
			ticks += 1;
			admitted += u64::from(free);
			if now > 1_800_000 {
				late += 1;
				admitted_late += u64::from(free);
			}
		}
		// Measured as the share of time a post finds a free place: over the
		// first hour, and over its second half once every gap is at its cap.
		assert!(admitted * 10 >= ticks * 7, "posts admitted {admitted} of {ticks}");
		assert!(
			admitted_late * 4 >= late * 3,
			"posts admitted {admitted_late} of {late}"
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
