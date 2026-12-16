//! A failure as a page reads it: the code, detail and retry advice its class
//! holds, beside the status and rendered reason. Every edge that hands a
//! failure to a page writes it from this one projection.
use super::Error;
use rooms_application::{
	admission::RetryAdvice,
	failure::{Failure, FailureCode},
};
use std::borrow::Cow;

pub struct Projection<'a> {
	pub status: Option<i32>,
	pub reason: Cow<'a, str>,
	pub code: Option<FailureCode>,
	pub detail: Cow<'a, str>,
	pub advice: Option<RetryAdvice>,
}
impl<'a> Projection<'a> {
	fn binding(error: &'a glowcap::Error) -> Self {
		let reason = error.message().unwrap_or("");
		Self::new(
			Some(error.code()),
			Cow::Borrowed(reason),
			rooms_glowcap::client::binding_failure(error),
		)
	}
	fn new(status: Option<i32>, reason: Cow<'a, str>, failure: Option<Failure<'_>>) -> Self {
		Self {
			status,
			detail: failure.map_or_else(|| reason.clone(), |failure| Cow::Owned(failure.detail.into())),
			code: failure.map(|failure| failure.code),
			advice: failure.and_then(Failure::retry_advice),
			reason,
		}
	}
	/// A failure with no binding status. Its code is the one its error holds
	/// as a value, never one read from the rendered text.
	fn local(error: &impl std::fmt::Display, failure: Option<Failure<'_>>) -> Self {
		Self::new(None, Cow::Owned(error.to_string()), failure)
	}
	pub fn value(&self) -> serde_json::Value {
		serde_json::json!({
			"status": self.status, "reason": self.reason, "code": self.code.map(FailureCode::wire),
			"detail": self.detail, "retryAfterMs": self.advice.map(|advice| advice.retry_ms),
			"scope": self.advice.map(|advice| advice.class.name()),
			"owner": self.advice.and_then(|advice| advice.owner.map(|owner| owner.name())),
		})
	}
}

impl Error {
	/// This failure as a page reads it.
	pub fn projection(&self) -> Projection<'_> {
		match self {
			Self::Cleanup { primary, .. } => primary.projection(),
			Self::Context { source, .. } => source.projection(),
			Self::Admission { refusal, owner } => Projection {
				status: None,
				reason: Cow::Owned(self.to_string()),
				detail: Cow::Owned(refusal.detail(*owner)),
				code: Some(refusal.code()),
				advice: refusal.retry_advice(*owner),
			},
			Self::Captp(error) => Projection::binding(error),
			Self::Peer(error) => match error.as_ref() {
				rooms_glowcap::client::Error::Binding(error) | rooms_glowcap::client::Error::Unsent(error) => {
					Projection::binding(error)
				}
				peer => Projection::local(peer, peer.failure()),
			},
			Self::Coded { code, detail } => {
				Projection::new(None, Cow::Borrowed(detail), Some(Failure { code: *code, detail }))
			}
			Self::Storage(_)
			| Self::Platform(_)
			| Self::Refused(_)
			| Self::Invalid(_)
			| Self::Busy(_)
			| Self::Exhausted(_)
			| Self::Stale(_)
			| Self::Closed(_)
			| Self::Uncertain(_) => Projection::local(self, None),
		}
	}
}
