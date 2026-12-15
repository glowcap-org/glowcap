use super::Session;
use std::collections::BTreeSet;

/// An open session, and where each prompt of the turn stands. The adapter
/// answers a prompt with the message id it inserted the prompt as, and then
/// echoes the prompt as a user message of that id. The prompt joins the work
/// under way where that echo comes, because the echo and the work's `idle`
/// share one stream of updates. An echo belongs to the run only when an
/// answer already named its message. Any other echo is the agent's own user
/// message, or another conversation's in a shared session, and joins
/// nothing. A prompt answered and never echoed leaves the run owed until its
/// deadline. A turn that was cancelled or failed owns nothing it sends
/// after, so the prompts it left are dropped as the adapter answers them.
pub(super) struct Open {
	pub(super) session: Session,
	/// Whether the agent last reported foreground work under way.
	pub(super) busy: bool,
	/// The prompts sent and not yet answered, by request id.
	pub(super) inserting: BTreeSet<u64>,
	/// The prompts answered whose echo has not been read, by message id.
	pub(super) unechoed: BTreeSet<String>,
	/// The messages of this run echoed into the work under way.
	pub(super) echoed: BTreeSet<String>,
	/// Whether the turn was cancelled or failed.
	pub(super) dropped: bool,
	/// A shared turn shows at most one notice about an unscoped interaction.
	pub(super) warned_unscoped: bool,
}

impl Open {
	pub(super) fn new(session: Session, busy: bool) -> Self {
		Self {
			session,
			busy,
			inserting: BTreeSet::new(),
			unechoed: BTreeSet::new(),
			echoed: BTreeSet::new(),
			dropped: false,
			warned_unscoped: false,
		}
	}

	/// Whether a prompt of this run waits for work to end.
	pub(super) fn owed(&self) -> bool {
		!self.inserting.is_empty() || !self.unechoed.is_empty() || !self.echoed.is_empty()
	}

	/// Whether a prompt of this run joined the work under way.
	pub(super) fn joined_work(&self) -> bool {
		!self.echoed.is_empty()
	}

	/// Whether `message` is a prompt of this turn that joined the work under
	/// way.
	pub(super) fn confirmed_prompt(&self, message: &str) -> bool {
		!self.dropped && self.echoed.contains(message)
	}

	pub(super) fn foreground_is_unrelated(&self) -> bool {
		self.busy && !self.owed()
	}

	/// No work is under way or owed, so a prompt starts new work.
	pub(super) fn quiet(&self) -> bool {
		!self.busy && !self.owed()
	}

	/// The adapter answered a prompt with `message`, whose echo comes next. A
	/// dropped turn takes no echo.
	pub(super) fn answered(&mut self, message: &str) {
		if !self.dropped {
			self.unechoed.insert(message.to_owned());
		}
	}

	/// The adapter echoed `message`. Whether this is where the run's prompts
	/// first joined the work under way, so that what the work said before was
	/// not said to them. An echo of a message no answer named joins nothing.
	pub(super) fn note_echo(&mut self, message: &str) -> bool {
		if !self.unechoed.remove(message) {
			return false;
		}
		let first = self.echoed.is_empty();
		self.echoed.insert(message.to_owned());
		first
	}

	/// The work under way ended, with every message echoed into it. A prompt
	/// answered and not yet echoed joins later work.
	pub(super) fn ended(&mut self) {
		self.busy = false;
		self.echoed.clear();
	}

	/// The turn ends here. Prompts answered and not yet echoed are dropped,
	/// and so are those still being inserted once the adapter answers them.
	/// Whether the adapter has anything of the turn left to cancel.
	pub(super) fn drop_turn(&mut self, separate_audience: bool) -> bool {
		let running = self.owed() || self.busy && !separate_audience;
		self.dropped = true;
		self.unechoed.clear();
		running
	}

	/// A new turn starts on the session.
	pub(super) fn next_turn(&mut self) {
		self.dropped = false;
		self.warned_unscoped = false;
	}
}
