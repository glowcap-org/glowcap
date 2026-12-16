//! Sending one prepared command and reading how it stands. A command is
//! delivered and given a bounded wait to settle. A failure says whether it
//! proves nothing was dispatched, and a receipt that reads as never sent is
//! given back so it leaves the session's window.
use super::{ClientError, EffectStatus, Error, View, keep::Effect};
use rooms_application::room::authority::REQUEST_TIMEOUT_MS;
use rooms_glowcap::client::{Deadline, Tasks, workspace::Command};

impl<D: Deadline + Tasks + Clone + 'static> View<D> {
	/// Deliver the command, then wait a bounded time for a pending effect to
	/// settle. A status still `Pending` at the bound is returned as it is.
	pub(super) async fn submit(&self, command: &Command<D>, base: u64) -> Result<EffectStatus, Error> {
		self.submit_for(command, base, REQUEST_TIMEOUT_MS).await
	}
	/// [`Self::submit`], waiting up to `wait_ms` for the effect to settle.
	pub(super) async fn submit_for(
		&self,
		command: &Command<D>,
		base: u64,
		wait_ms: u64,
	) -> Result<EffectStatus, Error> {
		self.submitted_for(command, base, wait_ms)
			.await
			.map_err(Failed::into_error)
	}
	/// [`Self::submit`], with its failure saying whether it proves the command
	/// was never dispatched: nothing reached the session and the session
	/// admitted nothing, so the caller owes no look at it.
	pub(super) async fn submitted(&self, command: &Command<D>, base: u64) -> Result<EffectStatus, Failed> {
		self.submitted_for(command, base, REQUEST_TIMEOUT_MS).await
	}
	async fn submitted_for(&self, command: &Command<D>, base: u64, wait_ms: u64) -> Result<EffectStatus, Failed> {
		let status = command.submit().await.map_err(|error| (error, false));
		let status = match status {
			Ok(EffectStatus::Pending) => match self.client.platform().within(wait_ms, command.receive()).await {
				Some(settled) => settled.map_err(|error| (error, true)),
				None => Ok(EffectStatus::Pending),
			},
			other => other,
		};
		match status {
			// A give-back the session refuses leaves the receipt for the
			// caller's look, which gives it back again.
			Ok(status) => self
				.unsent_given_back(command, status)
				.await
				.map_err(Failed::Dispatched),
			Err((error, delivered)) => {
				let unsent = !delivered && error.known_absent();
				let error = self.after_send(error, base, delivered).await;
				Err(if unsent {
					Failed::Unsent(error)
				} else {
					Failed::Dispatched(error)
				})
			}
		}
	}
	/// A failure after delivery began is unknown unless the session proved the
	/// effect was never dispatched.
	async fn after_send(&self, error: ClientError, base: u64, delivered: bool) -> Error {
		let lost = error.connection_failed() || matches!(error, ClientError::Observation(_));
		if (delivered || !error.known_absent()) && lost {
			Error::Uncertain { base, cause: error }
		} else {
			self.failure(error).await
		}
	}
	pub(super) async fn observed(&self, command: &Command<D>) -> Result<EffectStatus, Error> {
		match command.status().await {
			Ok(status) => self.unsent_given_back(command, status).await,
			Err(error) => Err(self.failure(error).await),
		}
	}
	/// `status`, once a receipt it reads as `Unsent` is given back. A receipt
	/// that never went out keeps its place in the session's window until its
	/// source gives it back, and nothing is left to keep from it.
	async fn unsent_given_back(&self, command: &Command<D>, status: EffectStatus) -> Result<EffectStatus, Error> {
		if status == EffectStatus::Unsent {
			self.settled(self.give_back(Effect::Command(command)).await).await?;
		}
		Ok(status)
	}
}

/// How a submitted command failed.
pub(super) enum Failed {
	/// Nothing reached the session, and the session admitted nothing.
	Unsent(Error),
	/// The command may have been dispatched.
	Dispatched(Error),
}

impl Failed {
	fn into_error(self) -> Error {
		match self {
			Self::Unsent(error) | Self::Dispatched(error) => error,
		}
	}
}
