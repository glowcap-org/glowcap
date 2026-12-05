//! Settling a line another access sent: its echo alone decides, and the line
//! is recorded as replaced (`ledger/replaced.rs`), so this access neither
//! keeps, releases, nor sends it again.
use super::{
	Delivery,
	pace::{Next, Tries},
};
use crate::bot::{
	error::Error,
	fault::{self, Kill},
	gate::Notice,
	ledger::Replaced,
	rooms::{Base, Cursor, Echo, Rooms},
	words::{self, CANNOT_SAY_WHETHER, MOVED_ON},
};

impl<R: Rooms> Delivery<'_, '_, R> {
	/// Settle a line another access sent and left unsettled by its echo alone,
	/// and record it as replaced. This access neither keeps, releases, nor
	/// sends the line again.
	pub(super) async fn by_echo(&self, after: &Cursor, base: Base, tries: &mut Tries) -> Result<Next, Error> {
		let found = match self.echo(after).await {
			Ok(echo) => echo == Echo::Found,
			Err(error) => return self.failed(&error, tries),
		};
		self.notice(if found { Notice::Posted } else { Notice::Unconfirmed })?;
		let next = self.replaced(base, tries)?;
		if found {
			self.log_left("posted");
		} else {
			self.unconfirmed(&format!(
				"the session {} {}, {}, posted. {}",
				CANNOT_SAY_WHETHER,
				self.line.operation,
				words::NOT_SENT_HERE,
				MOVED_ON
			));
		}
		Ok(next)
	}

	/// Settle a line another access sent and committed, or owed a release, and
	/// record it as replaced.
	pub(super) fn leave(&self, what: &str, base: Base, tries: &mut Tries) -> Result<Next, Error> {
		let next = self.replaced(base, tries)?;
		self.log_left(what);
		Ok(next)
	}

	/// Record the line settled and replaced in one write, then move to the
	/// next.
	pub(super) fn replaced(&self, base: Base, tries: &mut Tries) -> Result<Next, Error> {
		let record = Replaced {
			operation: self.line.operation.to_owned(),
			base,
			conversation: self.line.conversation.clone(),
			text: self.line.text.to_owned(),
			does: self.line.does.clone(),
		};
		let dropped = self
			.env
			.ledger
			.borrow_mut()
			.part_replaced(self.env.store, self.id, record)?;
		if let Some(dropped) = dropped {
			self.log(&format!(
				"the session holds more receipts of lines another access sent than it has places, so the record of \
				 operation {} is dropped and its receipt stays until its access is revoked",
				dropped.operation
			));
		}
		fault::hit_on(self.slot, Kill::AfterRecord);
		tries.settled();
		self.env.publish();
		Ok(Next::Now)
	}

	/// Log a line settled by its echo: what became of it, and that this access
	/// holds no receipt of it.
	pub(super) fn log_left(&self, what: &str) {
		self.log(&format!(
			"operation {} {what}. {}, so its receipt stays with the access that sent it until that access keeps it or is \
			 revoked",
			self.line.operation,
			words::NO_RECEIPT_HELD
		));
	}
}
