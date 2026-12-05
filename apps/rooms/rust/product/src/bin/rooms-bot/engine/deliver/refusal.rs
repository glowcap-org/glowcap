//! What a refusal, a failure, or a conflict from the session comes to for the
//! line in flight: the line goes out under a new operation, waits for the
//! session, or is replaced by a failure line. Neither the agent line nor a
//! rewrite of it fails its turn.
use super::{
	Delivery, finish,
	pace::{MAX_REISSUES, Next, Tries},
};
use crate::bot::{
	engine::failure_part,
	error::Error,
	gate::Notice,
	ledger::{Content, Slot},
	rooms::{Does, Rooms, RoomsError, RoomsErrorKind},
	status::Activity,
	words::SENDING_UNDER_NEW,
};

/// Starts the line for a rewrite the session refused for good.
pub(super) const REWRITE_REFUSED: &str =
	"the session refused the rewrite of the agent line, so its text goes out as an ordinary line";

impl<R: Rooms> Delivery<'_, '_, R> {
	pub(super) fn conflict(&self, tries: &mut Tries) -> Result<Next, Error> {
		self.reissued(
			&format!("the session committed nothing for operation {}", self.line.operation),
			tries,
		)
	}

	/// Give the line a new operation, after `why` said the one it was sent
	/// under cannot stand, and wait before sending it.
	pub(super) fn reissued(&self, why: &str, tries: &mut Tries) -> Result<Next, Error> {
		tries.ended();
		tries.reissues = tries.reissues.saturating_add(1);
		self.log(&format!("{why}. {SENDING_UNDER_NEW}"));
		self.env.ledger.borrow_mut().reissue(
			self.env.store,
			self.id,
			crate::bot::identity::new_action(self.env.store.root())?,
		)?;
		Ok(Next::After(if tries.reissues <= MAX_REISSUES {
			tries.standard.next()
		} else {
			tries.slow.next()
		}))
	}

	pub(super) fn failed(&self, error: &RoomsError, tries: &mut Tries) -> Result<Next, Error> {
		self.log(&format!(
			"sending operation {} to {}: {error}",
			self.line.operation, self.line.conversation
		));
		// Only `Refused` is a verdict on this line. The rest are about the
		// access or the session, and the line waits for them.
		if error.kind == RoomsErrorKind::Refused {
			self.env.facts.borrow_mut().failed(Activity::Sending, error);
		} else {
			self.env.access_failed(Activity::Sending, error);
		}
		self.env.publish();
		Ok(match error.kind {
			RoomsErrorKind::Refused => {
				return self.abandon(&format!("the session refused my reply ({})", error.message), tries);
			}
			// The access state is recorded above. A paused access is waited out,
			// which `drive` paces, and a revoked or denied one ends serving.
			RoomsErrorKind::Paused | RoomsErrorKind::Revoked | RoomsErrorKind::Denied => Next::Access,
			RoomsErrorKind::Unreachable | RoomsErrorKind::Uncertain | RoomsErrorKind::Exists => {
				let wait = tries.standard.next();
				Next::After(error.retry_after.map_or(wait, |advised| advised.max(wait)))
			}
		})
	}

	/// Replace the lines not yet sent with one failure line. When the lines
	/// were the failure line already, close the turn instead. Neither the agent
	/// line nor a rewrite of it fails the turn: the turn goes on without an
	/// agent line, and a refused rewrite goes out as an ordinary line.
	pub(super) fn abandon(&self, reason: &str, tries: &mut Tries) -> Result<Next, Error> {
		tries.ended();
		match (self.slot, &self.line.does) {
			(Slot::Agent, _) => return self.without_agent_line(reason, tries),
			(Slot::Reply, Does::Rewrite { .. }) => {
				self.log(&format!("{REWRITE_REFUSED}: {reason}"));
				self.env.ledger.borrow_mut().rewrite_refused(
					self.env.store,
					self.id,
					crate::bot::identity::new_action(self.env.store.root())?,
				)?;
				return Ok(Next::Now);
			}
			(Slot::Reply, Does::Say { .. }) => {}
		}
		match self.content {
			Content::Answer => {
				let part = failure_part(self.env, self.id, reason)?;
				self.env.ledger.borrow_mut().fail_rest(self.env.store, self.id, part)?;
				Ok(Next::Now)
			}
			Content::Failure | Content::Availability => {
				self.notice(Notice::Refused)?;
				self.log(&format!("the notice could not be sent: {reason}"));
				finish(self.env, self.id, self.line.conversation)?;
				Ok(Next::Finished)
			}
		}
	}

	/// Settle an agent line the session refused. Its receipt is released
	/// first when it was sent, as any given-up line's is.
	fn without_agent_line(&self, reason: &str, tries: &mut Tries) -> Result<Next, Error> {
		self.log(&format!("the agent line was not posted: {reason}"));
		let base = self
			.env
			.ledger
			.borrow()
			.in_flight(self.id)
			.and_then(|flight| flight.attempt.base());
		match base {
			Some(base) => {
				self.releasing(base)?;
				Ok(Next::Now)
			}
			None => self.settled(None, tries),
		}
	}
}
