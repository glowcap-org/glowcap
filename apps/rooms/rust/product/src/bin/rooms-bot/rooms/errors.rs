use std::{fmt, time::Duration};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RoomsErrorKind {
	/// The session refused this request. Repeating it unchanged will not help.
	/// This is a verdict on the request, never on the bot's access.
	Refused,
	/// The session does not admit the bot's access: the link is unknown or out
	/// of scope. This is a verdict on the access, never on one request, and it
	/// ends serving as a revoked access does.
	Denied,
	/// The bot's access is paused. It resumes when its grantor resumes it.
	Paused,
	/// The bot's access is revoked. Only a new grant restores it.
	Revoked,
	/// The session cannot be reached, did not answer usefully, or asked for
	/// the same request again soon. The request is tried again with backoff,
	/// and never sooner than a wait the session advised.
	Unreachable,
	/// A send's outcome is unknown. Observe the same operation.
	Uncertain,
	/// The file to save is already there.
	Exists,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RoomsError {
	pub kind: RoomsErrorKind,
	pub message: String,
	/// How long the session asked the bot to wait before it tries the same
	/// request again, when it refused it for pacing.
	pub retry_after: Option<Duration>,
	/// Whether the session refused the request before it dispatched anything
	/// or held a receipt for it, as an admission refusal proves. Such a
	/// request is known not sent.
	pub refused_before_dispatch: bool,
	/// The failure code the session refused the request with, when it named one.
	pub code: Option<rooms_application::failure::FailureCode>,
}
impl RoomsError {
	pub fn new(kind: RoomsErrorKind, message: impl ToString) -> Self {
		Self {
			kind,
			message: message.to_string(),
			retry_after: None,
			refused_before_dispatch: false,
			code: None,
		}
	}

	pub fn live_object_gone(&self) -> bool {
		self.kind == RoomsErrorKind::Refused
			&& self.code == Some(rooms_application::failure::FailureCode::LiveObjectGone)
	}

	pub(super) fn gone_live_object(message: impl ToString) -> Self {
		Self {
			code: Some(rooms_application::failure::FailureCode::LiveObjectGone),
			..Self::new(RoomsErrorKind::Refused, message)
		}
	}

	pub(super) fn transcript_host_timed_out() -> Self {
		Self::new(
			RoomsErrorKind::Unreachable,
			"the session did not confirm hosting the turn's transcript in time",
		)
	}

	pub(super) fn standing_open_timed_out() -> Self {
		Self::new(
			RoomsErrorKind::Unreachable,
			"the session did not confirm opening the agent's session view",
		)
	}

	pub(super) fn operator_open_timed_out() -> Self {
		Self::new(
			RoomsErrorKind::Unreachable,
			"the session did not confirm opening the operator reference",
		)
	}
}
impl fmt::Display for RoomsError {
	fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
		self.message.fmt(f)
	}
}
impl std::error::Error for RoomsError {}

#[derive(Debug)]
pub enum OpenLiveError {
	/// No open was dispatched, or the host refused it.
	Failed(RoomsError),
	/// An open may have reached the host, but its object number is unknown.
	Unconfirmed { connection: u64, error: RoomsError },
}

#[derive(Debug)]
pub enum TranscriptHostError {
	Open(OpenLiveError),
	/// The exact object opened and still needs to be withdrawn.
	Unlinked {
		handle: super::Handle,
		error: RoomsError,
	},
}
