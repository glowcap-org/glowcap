//! Shared wake progress, exact source checks and membership shutdown barriers.
use super::*;
use crate::session::managed::awaited::Sent;
use rooms_glowcap::client::workspace::Command;
use std::borrow::Borrow;

/// How long a worker that ends waits to give up its pending preference's
/// receipt: one run of its executor, then one release request.
const RELEASE_BOUND_MS: u64 = rooms_application::content::session::effects::RUNNING_BOUND_MS
	+ rooms_application::room::authority::REQUEST_TIMEOUT_MS;

impl<P: Tasks + Deadline + Clone + 'static> Worker<P> {
	pub(super) async fn cleanup(&mut self) -> Result<()> {
		self.connection_expiry_pending |= self.retirement.as_ref().is_some_and(|owner| owner.connection_lost());
		let closed = self
			.inbox
			.close()
			.await
			.map_err(|error| Error::from(error).with_context("closing membership inbox"));
		let retired = async {
			if let Some(submission) = self.submission.as_mut() {
				// Observe the actual local admission before releasing its registry
				// slot. A lost wait cannot justify a fresh subscription at close.
				let _terminal = closing(
					&self.platform,
					submission.completed(),
					&self.finished,
					self.stopping.clone(),
					self.retrying.clone(),
					"membership admission remains pending during close",
				)
				.await;
				self.submission.take();
			}
			if let Some(retirement) = &self.retirement {
				if matches!(self.lease, Some(Lease::Direct)) && self.direct_retired().await? {
					let budget = self
						.budget
						.upgrade()
						.ok_or_else(|| Error::closed("membership registry closed"))?;
					self.platform
						.within(20_000, budget.close_direct_connection(retirement))
						.await
						.ok_or_else(|| Error::uncertain("direct connection retirement remains pending"))??;
				}
				self.platform
					.within(20_000, retirement.close())
					.await
					.ok_or_else(|| Error::uncertain("membership retirement remains pending during close"))??;
				self.retirement.take();
			}
			Ok(())
		}
		.await
		.map_err(|error: Error| error.with_context("retiring upstream membership"));
		// Directory retirement can obsolete a room's nickname selection before
		// its own end observer runs. Cleanup still owns the exact acquired lease.
		// Refusal by its original source cannot skip private endpoint retirement.
		let expired = if self.connection_expiry_pending {
			let result = self.expire_connection_lease().await;
			if result.is_ok() {
				self.connection_expiry_pending = false;
			}
			result
		} else {
			Ok(())
		};
		crate::cleanup::combine(closed, crate::cleanup::combine(retired, expired))
	}
	pub(super) async fn changed(&mut self) -> Result<bool> {
		if *self.stopping.borrow() {
			return Ok(false);
		}
		// A delivery from the room wakes the worker only while a preference
		// waits for that evidence, so room traffic costs nothing otherwise.
		let unconfirmed = self.preferences.unconfirmed();
		let result = tokio::select! {
		biased;
		_ = self.stopping.changed() => return Ok(false),
		_ = self.retrying.changed() => {
			self.resends.reset();
			self.preferences.resend_unconfirmed();
			self.changes.retry();
			return Ok(true);
		},
		_ = async {
			if !unconfirmed || self.heard.changed().await.is_err() {
				std::future::pending::<()>().await;
			}
		} => {
			// A busy room that keeps losing the change is sent it again once
			// the gap since the last loss has passed.
			if self.resends.admits(self.platform.monotonic_millis()) {
				self.preferences.resend_unconfirmed();
			}
			Ok(())
		},
		_ = async {
			match &mut self.profile_updates {
				Some(updates) => { let _closed = updates.changed().await; }
				None => std::future::pending().await,
			}
		} => Ok(()),
		result = self.changes.changed() => result,
		};
		let result = match result {
			Ok(()) => {
				let _inspection = self.changes.inspect().await;
				self.workspace.describe_access().await.map_err(Error::from)
			}
			Err(error) => Err(error),
		};
		match result {
			Ok(state) => Ok(!matches!(
				state.view(),
				loam::UseDescription::Revoked | loam::UseDescription::OutOfScope
			)),
			Err(failure) => self.read_failed(failure).await,
		}
	}
	/// Publish a failed read and wait for the retry. A worker that was ready
	/// is ready again at the retry. One that was pending or failed stays
	/// pending, as the retry left it, until its caller publishes what the
	/// next attempt led to. False when the worker is stopping.
	pub(super) async fn read_failed(&mut self, failure: Error) -> Result<bool> {
		let before = self.ready.send_replace(Some(Err(failure)));
		if !self.retry_wait().await? {
			return Ok(false);
		}
		if matches!(before, Some(Ok(()))) {
			self.ready.send_replace(before);
		}
		Ok(true)
	}
	/// Give up the receipt of `sent`, whose outcome reads unknown, so it holds
	/// no place in the session's request list. `Some(true)` once it is
	/// released. `Some(false)` when its executor still runs, after the next
	/// change, so the caller reads its status again as for a pending command.
	/// A failed release is published and asked again after the next change or
	/// retry. None when the worker stops.
	pub(super) async fn release<C: Borrow<Command<P>>>(&mut self, sent: &Sent<C>) -> Result<Option<bool>> {
		let Some(released) = self
			.stage(|| async { sent.release().await.map_err(Error::from) })
			.await?
		else {
			return Ok(None);
		};
		if released {
			return Ok(Some(true));
		}
		Ok(self.changed().await?.then_some(false))
	}
	/// [`Self::release`], and whether the peer answered `sent` with a failure
	/// of its own. The receipt holds that line, so it is read before the
	/// release gives the receipt up. A line that cannot be read counts as an
	/// answer that was lost.
	pub(super) async fn release_answered<C: Borrow<Command<P>>>(
		&mut self,
		sent: &Sent<C>,
	) -> Result<Option<(bool, bool)>> {
		let answered = sent
			.result()
			.await
			.err()
			.is_some_and(|failure| Error::from(failure).answered());
		Ok(self.release(sent).await?.map(|released| (released, answered)))
	}
	/// Give up the pending preference's receipt as this worker ends, so a
	/// command that never settles holds no place in the session's request
	/// list. A running executor settles or pauses within the run bound, so the
	/// release waits on the receipt and asks again, within that bound and one
	/// request after it.
	pub(super) async fn release_abandoned(&mut self) {
		let Some(sent) = self.preferences.abandon() else {
			return;
		};
		// tolerant: a release the session refuses, which includes every
		// release while the session itself closes, leaves the receipt
		// unresolved, and it keeps one place in the session's request list
		// until its source releases it.
		let _released = self
			.platform
			.within(RELEASE_BOUND_MS, async {
				while !sent.release().await? {
					sent.command().receive().await?;
				}
				Ok::<(), rooms_glowcap::client::Error>(())
			})
			.await;
	}
	/// Wait for the person's retry, and say whether the worker goes on.
	pub(super) async fn retry_wait(&mut self) -> Result<bool> {
		self.retry_within(None).await
	}
	/// Wait to ask again after an answer that was lost, and say whether the
	/// worker goes on. The wait is one delay of the worker's finite window, or
	/// the person's retry when that comes first. Past the window only the
	/// person's retry ends it.
	pub(super) async fn ask_again(&mut self) -> Result<bool> {
		let delay = self.rate_retry.delay(0, self.platform.monotonic_millis());
		self.retry_within(delay).await
	}
	/// Wait for the person's retry, which opens a new window, or for `delay`
	/// when there is one.
	async fn retry_within(&mut self, delay: Option<u64>) -> Result<bool> {
		tokio::select! {
			biased;
			_ = self.stopping.changed() => Ok(false),
			result = self.retrying.changed() => {
				result.map_err(|_| Error::closed("Membership retry owner closed"))?;
				self.rate_retry.reset();
				self.changes.retry();
				Ok(true)
			},
			_ = self.platform.within(delay.unwrap_or(0), core::future::pending::<()>()), if delay.is_some() => {
				Ok(!*self.stopping.borrow())
			},
		}
	}
}

/// A caller's deadline reports uncertainty without suspending the actual
/// receiver. Late local admission still needs polling to drive its committed
/// continuation. Keeping an unpolled future would deadlock retirement.
async fn closing<P: Deadline, T>(
	platform: &P,
	pending: impl std::future::Future<Output = T>,
	finished: &watch::Sender<Option<Result<()>>>,
	mut stopping: watch::Receiver<bool>,
	mut retrying: watch::Receiver<u64>,
	message: &str,
) -> T {
	tokio::pin!(pending);
	stopping.borrow_and_update();
	retrying.borrow_and_update();
	loop {
		if let Some(result) = platform.within(20_000, pending.as_mut()).await {
			return result;
		}
		finished.send_replace(Some(Err(Error::uncertain(message.to_owned()))));
		tokio::select! {
			result = pending.as_mut() => return result,
			_ = stopping.changed() => {},
			_ = retrying.changed() => {},
		}
	}
}
