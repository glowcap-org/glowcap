use super::Session;
use std::collections::{BTreeSet, VecDeque};

/// An open session, and where each prompt of the turn stands. A prompt joins
/// the work under way where the adapter echoes its message, because the echo
/// and the work's `idle` share one stream of updates. The adapter's answer
/// to a prompt names that message, and it may come before or after the echo,
/// even after the work ends, so a prompt is matched to its work by message
/// id. An adapter that never echoes leaves the run owed until its deadline.
/// The agent may write a user message of its own, which the bot cannot tell
/// from an echo, so an echo counts only when it names a message the adapter
/// answered this turn with, or arrives while a prompt of this turn is being
/// inserted. A turn that was cancelled or failed owns nothing it sends after,
/// so the prompts it left are dropped as the adapter answers them.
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
	/// The messages of this turn whose work ended, or which it dropped.
	pub(super) finished: BTreeSet<String>,
	/// The messages earlier turns dropped before their echo was read, oldest
	/// first. A late echo of one belongs to no turn.
	pub(super) abandoned: VecDeque<String>,
	/// Whether the turn was cancelled or failed.
	pub(super) dropped: bool,
}

/// The most dropped messages a thread remembers. Each Stop leaves at most the
/// few prompts of its turn, and an adapter echoes a message soon after it
/// answers it, so an older one is past echoing.
const MAX_ABANDONED: usize = 32;

impl Open {
	pub(super) fn new(session: Session, busy: bool) -> Self {
		Self {
			session,
			busy,
			inserting: BTreeSet::new(),
			unechoed: BTreeSet::new(),
			echoed: BTreeSet::new(),
			finished: BTreeSet::new(),
			abandoned: VecDeque::new(),
			dropped: false,
		}
	}

	/// Remember `message` as dropped, so its late echo joins nothing.
	pub(super) fn abandon(&mut self, message: String) {
		if self.abandoned.len() == MAX_ABANDONED {
			self.abandoned.pop_front();
		}
		self.abandoned.push_back(message);
	}

	/// Whether a prompt of this run waits for work to end.
	pub(super) fn owed(&self) -> bool {
		!self.inserting.is_empty() || !self.unechoed.is_empty() || !self.echoed.is_empty()
	}

	/// Whether a prompt of this run joined the work under way.
	pub(super) fn joined_work(&self) -> bool {
		!self.echoed.is_empty()
	}

	/// No work is under way or owed, so a prompt starts new work.
	pub(super) fn quiet(&self) -> bool {
		!self.busy && !self.owed()
	}

	/// The prompt the adapter answered with `message` is inserted. Its echo
	/// may already have been read, and its work may already have ended.
	pub(super) fn answered(&mut self, message: &str) {
		if self.dropped {
			self.abandon(message.to_owned());
		} else if !self.echoed.contains(message) && !self.finished.contains(message) {
			self.unechoed.insert(message.to_owned());
		}
	}

	/// The adapter echoed `message`. Whether this is where the run's prompts
	/// first joined the work under way, so that what the work said before was
	/// not said to them. The echo marks that place whether the adapter answered
	/// the prompt before it or after.
	pub(super) fn note_echo(&mut self, message: &str) -> bool {
		if let Some(at) = self.abandoned.iter().position(|dropped| dropped == message) {
			self.abandoned.remove(at);
			return false;
		}
		let ours = self.unechoed.remove(message) || !self.inserting.is_empty();
		if !ours || self.dropped || self.finished.contains(message) {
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
		self.finished.append(&mut self.echoed);
	}

	/// The turn ends here. Prompts answered and not yet echoed are dropped,
	/// and so are those still being inserted once the adapter answers them.
	/// Whether the adapter has anything of the turn left to cancel.
	pub(super) fn drop_turn(&mut self) -> bool {
		let running = self.busy || self.owed();
		self.dropped = true;
		for message in std::mem::take(&mut self.unechoed) {
			self.abandon(message);
		}
		running
	}

	/// A new turn starts on the session.
	pub(super) fn next_turn(&mut self) {
		self.dropped = false;
		self.finished.clear();
	}
}
