//! One dispatched request, observed until its result is known. A directory
//! that lists another directory's room answers a join with that room's own
//! entrance, and the session subscribes there over its own connection.
use super::Observation;
use glowcap::{
	Argument, Host, Result,
	loam::{EffectExecution, EffectResult},
};
use rooms_application::{directory::creation::SUBSCRIBE_PUBLICATION, room::membership::SUBSCRIBE};

pub(super) struct Execution {
	call: EffectExecution,
	/// What a join says at the entrance it may be answered with, until it is
	/// said. Empty for every other request, whose answer is its result.
	subscription: Vec<Argument>,
	entered: Option<Entered>,
}
/// Both states outlive the task that polls them, so a resumed worker reads
/// this subscription and never sends a second one.
enum Entered {
	Waiting(Observation<Argument>),
	Answered(Result<Argument>),
}
impl Execution {
	pub fn new(call: EffectExecution, verb: &str, args: &[Argument]) -> Self {
		let subscription = match args {
			[_, subscription @ ..] if verb == SUBSCRIBE_PUBLICATION => subscription.to_vec(),
			_ => Vec::new(),
		};
		Self {
			call,
			subscription,
			entered: None,
		}
	}
	pub async fn completed(&mut self, host: &Host) -> Result<EffectResult> {
		if self.entered.is_none() {
			match self.call.completed().await? {
				EffectResult::Ready(Argument::Reference(entrance)) if !self.subscription.is_empty() => {
					let subscription = core::mem::take(&mut self.subscription);
					let host = host.clone();
					self.entered = Some(Entered::Waiting(Box::pin(async move {
						host.send(&entrance, SUBSCRIBE, &subscription).await
					})));
				}
				result => return Ok(result),
			}
		}
		if let Some(Entered::Waiting(answer)) = &mut self.entered {
			let answer = answer.await;
			self.entered = Some(Entered::Answered(answer));
		}
		Ok(match &self.entered {
			Some(Entered::Answered(Ok(membership))) => EffectResult::Ready(membership.clone()),
			Some(Entered::Answered(Err(error))) => EffectResult::Unknown(error.clone()),
			_ => EffectResult::Pending,
		})
	}
}
