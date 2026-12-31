//! One effect owner keeps form observation, credential write and submission.
use super::credentials::Credentials;
use crate::session::managed::{
	executor::Ending,
	results::{Prepared, Settlement},
};
use glowcap::{
	Argument, Result,
	loam::{self, Continuation, EffectExecution, EffectResult},
};
use rooms_application::{
	bridge::{self, Answers},
	content::session::bridge::Request,
	fields::SafeInteger,
	session::effect::Reply,
};
use std::{future::Future, pin::Pin, rc::Rc};

pub(in crate::session::managed) struct Intent {
	pub request: Request,
	pub id: SafeInteger,
	pub secrets: Answers,
	pub credentials: Rc<Credentials>,
}
type Storage = Pin<Box<dyn Future<Output = Result<Answers>>>>;
enum Phase {
	Inspect,
	Store(Storage),
	Submit,
	Finished,
}

/// A bounded worker owns one form request and one submit observation. Storage
/// owns its full future, lock and journal through interruption. Public answers
/// and secrets are combined only for target dispatch, never for receipt storage.
pub(in crate::session::managed) struct Pipeline {
	continuation: Continuation,
	intent: Intent,
	reply_bytes: usize,
	phase: Phase,
	pending: Option<EffectExecution>,
	answers: Option<Answers>,
}
impl Pipeline {
	pub fn new(continuation: Continuation, intent: Intent, reply_bytes: usize) -> Self {
		Self {
			continuation,
			intent,
			reply_bytes,
			phase: Phase::Inspect,
			pending: None,
			answers: None,
		}
	}
	async fn perform(&mut self, verb: &str, args: &[Argument]) -> Result<EffectResult> {
		if self.pending.is_none() {
			match self.continuation.execute(0, verb, args, self.reply_bytes) {
				Ok(execution) => self.pending = Some(execution),
				Err(error) => return Ok(EffectResult::Unsent(error)),
			}
		}
		let result = self
			.pending
			.as_mut()
			.ok_or_else(|| loam::refusal("bridge observation is not owned"))?
			.completed()
			.await?;
		if !matches!(result, EffectResult::Unknown(_)) {
			self.pending = None;
		}
		Ok(result)
	}
	/// Run the bridge to its ending. `Ok(None)` means it had already ended.
	/// A submit the bridge refused, or whose answer was lost, ends unknown with
	/// its reason (`Ending::Unknown`), which the member reads beside the form.
	/// Storing the credentials or combining the answers can fail after the
	/// credentials may have been taken, and an acknowledgment can be unreadable.
	/// None of them can run again, so each ends unresolved
	/// (`Ending::Unresolved`). The executor reports either cause. An observation
	/// that misses its deadline is an error instead, which pauses the job for
	/// its source to resume.
	pub async fn advance(&mut self) -> Result<Option<Ending>> {
		loop {
			match &mut self.phase {
				Phase::Inspect => {
					let result = self.perform(bridge::ASK, &[]).await?;
					let exact = match result {
						EffectResult::Ready(value) => {
							bridge::read_form(&rooms_glowcap::Value(&value)).ok().flatten().as_ref()
								== Some(&self.intent.request.bridge.declaration)
						}
						_ => false,
					};
					if !exact {
						self.phase = Phase::Finished;
						return Ok(Some(Ending::Settled(Settlement::absent())));
					}
					let credentials = self.intent.credentials.clone();
					let id = self.intent.id;
					let nonce = self.intent.request.credentials.clone();
					let reapply = self.intent.request.reapply.is_some();
					let secrets = core::mem::take(&mut self.intent.secrets);
					self.phase = Phase::Store(Box::pin(async move {
						if reapply {
							match nonce {
								Some(nonce) => credentials.answers(id, &nonce).await,
								None => Ok(Answers::default()),
							}
						} else {
							if secrets.is_empty() {
								return Ok(secrets);
							}
							credentials.stage(id, nonce, secrets.clone()).await?;
							Ok(secrets)
						}
					}));
				}
				Phase::Store(pending) => {
					let result = pending.await;
					self.phase = Phase::Finished;
					let secrets = match result {
						Ok(secrets) => secrets,
						Err(cause) => return Ok(Some(Ending::Unresolved(cause))),
					};
					let mut answers = self.intent.request.bridge.answers.clone();
					for (id, value) in secrets.iter() {
						if answers.insert(id.into(), value.clone()).is_err() {
							return Ok(Some(Ending::Unresolved(loam::refusal(
								"combined bridge answers exceed their bound",
							))));
						}
					}
					self.answers = Some(answers);
					self.phase = Phase::Submit;
				}
				Phase::Submit => {
					let args = [
						self.intent.request.bridge.action.as_str().into(),
						self.answers
							.as_ref()
							.ok_or_else(|| loam::refusal("bridge target answers are not held"))?
							.encode()
							.map_err(|_| loam::refusal("invalid bridge target answers"))?
							.into(),
					];
					let result = self.perform(bridge::SUBMIT, &args).await?;
					self.answers.take();
					self.phase = Phase::Finished;
					return match result {
						EffectResult::Ready(value) => match Prepared::read(Reply::Acknowledgment, &value, "", None) {
							Ok(Prepared::Complete(outcome)) => Ok(Some(Ending::Settled(outcome))),
							Ok(_) => unreachable!("acknowledgment has no acquisition"),
							Err(cause) => Ok(Some(Ending::Unresolved(cause))),
						},
						EffectResult::Unsent(error) => Ok(Some(Ending::Settled(Settlement::refused(&error)))),
						EffectResult::Unknown(error) => Ok(Some(Ending::Unknown(error))),
						EffectResult::Pending => unreachable!("completed bridge observation"),
					};
				}
				Phase::Finished => return Ok(None),
			}
		}
	}
}
