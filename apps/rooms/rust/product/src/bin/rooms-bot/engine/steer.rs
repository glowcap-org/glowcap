//! Telling a working turn what its asker said next. A turn whose harness
//! reads messages is open to this while its run takes input, and a line from
//! someone who asked it then joins the turn in the ledger and is said to the
//! harness, where it would otherwise wait for a turn of its own.
//!
//! The ledger keeps the line with the turn's other triggers, so a run that
//! follows this one, after a failure or a restart, is asked it with the rest.
//! A line with files is told once they are saved in the turn's working
//! directory, which is the loop's to fetch (`intake.rs`).
use super::feed::Feed;
use crate::bot::{
	classify::Trigger,
	error::Error,
	inbox::Fetched,
	ledger::{Ledger, MAX_TRIGGERS, TurnId},
	prompt,
	rooms::ConversationId,
	store::Store,
};
use std::{cell::RefCell, collections::BTreeMap, rc::Rc};
use tokio::sync::mpsc;

struct Steer {
	turn: TurnId,
	said: mpsc::Sender<String>,
	feed: Option<Rc<Feed>>,
}

/// The turns open to what their asker says, by conversation. A conversation
/// runs one turn at a time, so it has at most one.
#[derive(Default)]
pub struct Steers(RefCell<BTreeMap<ConversationId, Steer>>);

/// A turn's place in [`Steers`], which it leaves when this drops.
pub struct Open<'a> {
	steers: &'a Steers,
	conversation: &'a ConversationId,
}

impl Drop for Open<'_> {
	fn drop(&mut self) {
		self.steers.0.borrow_mut().remove(self.conversation);
	}
}

impl Steers {
	/// Open turn `turn` of `conversation` for one run. The receiver is the
	/// run's: it closes when the run will tell its harness nothing more, and
	/// from then on nothing joins the turn.
	pub fn open<'a>(
		&'a self,
		conversation: &'a ConversationId,
		turn: TurnId,
		feed: Option<Rc<Feed>>,
	) -> (Open<'a>, mpsc::Receiver<String>) {
		// A turn takes at most this many triggers, and its first is the prompt.
		let (said, heard) = mpsc::channel(MAX_TRIGGERS);
		self.0
			.borrow_mut()
			.insert(conversation.clone(), Steer { turn, said, feed });
		(
			Open {
				steers: self,
				conversation,
			},
			heard,
		)
	}

	/// Tell the working turn of `conversation` what `trigger` says, when it is
	/// more from someone who asked that turn and the run still takes input.
	/// The ledger holds the trigger before the run is told, and the turn's
	/// record shows it as asked. A line is not told until its files are
	/// saved: `fetched` is what became of them, and `Told::Fetch` says the
	/// line would be told if it had it. `Told::Not` leaves everything as it
	/// was, and the trigger takes a turn of its own.
	pub fn tell(
		&self,
		ledger: &mut Ledger,
		store: &Store,
		conversation: &ConversationId,
		(trigger, fetched): (&Trigger, Option<&[Fetched]>),
	) -> Result<Told, Error> {
		let steers = self.0.borrow();
		let Some(steer) = steers.get(conversation) else {
			return Ok(Told::Not);
		};
		if !ledger.can_steer(steer.turn, trigger) {
			return Ok(Told::Not);
		}
		if !trigger.files.is_empty() && fetched.is_none() {
			return Ok(Told::Fetch(steer.turn));
		}
		let Ok(room) = steer.said.try_reserve() else {
			return Ok(Told::Not);
		};
		ledger.steer(store, steer.turn, trigger.clone())?;
		room.send(prompt::said(trigger, fetched.unwrap_or_default()));
		if let Some(feed) = &steer.feed {
			feed.asked(&trigger.text, trigger.said.clone());
		}
		Ok(Told::Yes)
	}
}

/// What telling a working turn a line came to.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Told {
	/// The run was told, and the turn holds the line.
	Yes,
	/// The turn `.0` would take the line once its files are saved in the
	/// turn's inbox.
	Fetch(TurnId),
	/// The line is not for the working turn, if there is one.
	Not,
}
