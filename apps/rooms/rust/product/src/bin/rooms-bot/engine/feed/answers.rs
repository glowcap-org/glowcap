//! The feed's answer authority, operator publication, and reader replies.
use super::{Feed, Lifecycle};
use crate::{
	harness::Asking,
	runner::{AnswerDelivery, Answering, OperatorListing, RequestedAnswer},
};
use rooms_application::live::{
	Held,
	transcript::{EntryId, Reply},
};
use std::cell::RefCell;
use tokio::sync::{mpsc, oneshot, watch};

/// Refuses an answer to a request that already settled.
pub(in crate::engine) const SETTLED: &str = "The request was already settled.";
/// Refuses an answer while the run has [`REPLIES`] of them left to read.
pub(super) const REPLY_QUEUE_FULL: &str = "The agent has too many answers waiting. Try again.";
/// Refuses an answer the request does not offer.
pub(super) const NOT_OFFERED: &str = "The request does not offer that answer.";
/// How many answers wait for the run to read them. A run reads each as it
/// comes, and every waiting request takes one answer.
pub(super) const REPLIES: usize = 16;

pub(super) struct Answers {
	askers_can_answer: bool,
	operator_listing: watch::Sender<OperatorListing>,
	pub(super) replied: RefCell<Option<mpsc::Sender<RequestedAnswer>>>,
}

impl Answers {
	pub(super) fn new(askers_can_answer: bool) -> Self {
		Self {
			askers_can_answer,
			operator_listing: watch::channel(OperatorListing::Pending).0,
			replied: RefCell::new(None),
		}
	}
}

impl Feed {
	pub(in crate::engine) fn accepts_answer_to(&self, key: &str) -> bool {
		let inner = self.inner.borrow();
		matches!(inner.state, Lifecycle::Feeding { .. }) && inner.record.accepts_answer_to(key)
	}

	/// Which requests a member can answer, and the answers readers give.
	/// Operator authority follows the live listing separately.
	pub fn answers(&self) -> (Answering, mpsc::Receiver<RequestedAnswer>) {
		let (send, receive) = mpsc::channel(REPLIES);
		if self.feeding() {
			self.answers.replied.replace(Some(send));
		}
		(
			Answering {
				questions: self.answers.askers_can_answer,
				approvals: false,
			},
			receive,
		)
	}

	/// The operator's reference lists the turn, so the operator answers any
	/// request through it.
	pub fn listed(&self) {
		let restored = self.listing() == OperatorListing::Restoring;
		self.answers
			.operator_listing
			.send_replace(OperatorListing::Listed { restored });
	}

	pub(in crate::engine) fn operator_listing(&self) -> watch::Receiver<OperatorListing> {
		self.answers.operator_listing.subscribe()
	}

	pub(in crate::engine) fn listing(&self) -> OperatorListing {
		*self.answers.operator_listing.borrow()
	}

	/// An earlier turn may regain its control once while its transcript's
	/// connection lives. A failed restoration cannot keep recycling the root.
	pub(in crate::engine) fn listing_lost(&self, can_restore: bool) {
		let next = match self.listing() {
			OperatorListing::Listed { restored: false } if can_restore => OperatorListing::Restoring,
			OperatorListing::Listed { .. } => OperatorListing::Unavailable,
			_ => return,
		};
		self.answers.operator_listing.send_replace(next);
	}

	pub(in crate::engine) fn listing_failed(&self) {
		self.answers.operator_listing.send_replace(OperatorListing::Unavailable);
	}

	/// Answer the waiting request whose control is numbered `control` with
	/// `reply`. The run that waits on it settles it.
	/// The receipt reports the response's transport outcome.
	pub fn answer(&self, control: Held, reply: Reply) -> Result<oneshot::Receiver<AnswerDelivery>, &'static str> {
		let mut inner = self.inner.borrow_mut();
		if !matches!(inner.state, Lifecycle::Feeding { .. }) {
			return Err(SETTLED);
		}
		let (key, request) = inner.record.request(control).ok_or(SETTLED)?;
		let answer = match reply {
			Reply::Answer(answer) if request.takes(&answer) => Some(answer),
			Reply::Answer(_) => return Err(NOT_OFFERED),
			Reply::Decline => None,
		};
		let key = key.to_owned();
		// A run that already ended has stopped waiting, and its record
		// declines what it left waiting.
		let (accepted, receipt) = oneshot::channel();
		self.answers
			.replied
			.borrow()
			.as_ref()
			.ok_or(SETTLED)?
			.try_send(RequestedAnswer {
				reply: (key, answer),
				accepted,
			})
			.map_err(|error| match error {
				mpsc::error::TrySendError::Full(_) => REPLY_QUEUE_FULL,
				mpsc::error::TrySendError::Closed(_) => SETTLED,
			})?;
		inner.record.answered(control);
		Ok(receipt)
	}

	/// The control of the request the step numbered `entry` asks while it
	/// waits, and whose answer it waits for.
	pub fn waiting_on(&self, entry: EntryId) -> Option<(Held, Asking)> {
		self.inner.borrow().record.waiting_on(entry)
	}
}
