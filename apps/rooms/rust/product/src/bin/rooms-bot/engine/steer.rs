//! Telling a working turn what its asker said next. A turn whose harness
//! reads messages is open to this while its run takes input, and a line from
//! someone who asked it then joins the turn in the ledger and is said to the
//! harness, where it would otherwise wait for a turn of its own.
//!
//! The ledger keeps the line with the turn's other triggers, so a run that
//! follows this one, after a failure or a restart, is asked it with the rest.
//! A line with files waits in a turn of its own while the loop saves them in
//! the working turn's directory (`intake.rs`), and moves into the working turn
//! once they are saved. What became of them is then recorded for the attempt,
//! so the prompt of each later run lists them. A line whose run ended first
//! keeps its own turn, which fetches its files.
use super::feed::Feed;
use crate::bot::{
	classify::Trigger,
	context,
	error::Error,
	fault::{self, Fail},
	inbox::{Fetched, Outcomes},
	ledger::{Ledger, MAX_TRIGGERS, TurnId},
	prompt,
	rooms::ConversationId,
	store::Store,
};
use rooms_platform::storage::StorageError;
use std::{
	cell::{Cell, RefCell},
	collections::BTreeMap,
	rc::Rc,
};
use tokio::sync::{mpsc, watch};

/// One run of a turn open in [`Steers`], distinct from every other run the
/// bot opens.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Run(u64);

struct Steer {
	turn: TurnId,
	run: Run,
	said: mpsc::Sender<String>,
	feed: Option<Rc<Feed>>,
	/// What became of the files of the lines the turn holds.
	files: Outcomes,
	/// Never sent on: it drops with the entry, which ends each [`Gone`].
	gone: watch::Sender<()>,
}

/// Ends once a run has left [`Steers`], so what works for the run alone
/// stops with it.
pub struct Gone(watch::Receiver<()>);

impl Gone {
	pub async fn wait(mut self) {
		while self.0.changed().await.is_ok() {}
	}
}

/// The turns open to what their asker says, by conversation. A conversation
/// runs one turn at a time, so it has at most one.
#[derive(Default)]
pub struct Steers {
	open: RefCell<BTreeMap<ConversationId, Steer>>,
	runs: Cell<u64>,
}

/// A run's place in [`Steers`], which it leaves when this drops.
pub struct Open<'a> {
	steers: &'a Steers,
	conversation: &'a ConversationId,
	run: Run,
}

impl Drop for Open<'_> {
	fn drop(&mut self) {
		let mut open = self.steers.open.borrow_mut();
		if open.get(self.conversation).is_some_and(|steer| steer.run == self.run) {
			open.remove(self.conversation);
		}
	}
}

impl Steers {
	/// Open turn `turn` of `conversation` for one run, which records in `files`
	/// what became of the files of each line it is told. The receiver is the
	/// run's: it closes when the run will tell its harness nothing more, and
	/// from then on nothing joins the turn.
	pub fn open<'a>(
		&'a self,
		conversation: &'a ConversationId,
		turn: TurnId,
		feed: Option<Rc<Feed>>,
		files: Outcomes,
	) -> (Open<'a>, mpsc::Receiver<String>) {
		// A turn takes at most this many triggers, and its first is the prompt.
		let (said, heard) = mpsc::channel(MAX_TRIGGERS);
		let run = Run(self.runs.get());
		self.runs.set(run.0.wrapping_add(1));
		let steer = Steer {
			turn,
			run,
			said,
			feed,
			files,
			gone: watch::channel(()).0,
		};
		self.open.borrow_mut().insert(conversation.clone(), steer);
		(
			Open {
				steers: self,
				conversation,
				run,
			},
			heard,
		)
	}

	/// What ends once run `run` of `conversation` has left, at once when it
	/// has already.
	pub fn gone(&self, conversation: &ConversationId, run: Run) -> Gone {
		match self.open.borrow().get(conversation) {
			Some(steer) if steer.run == run => Gone(steer.gone.subscribe()),
			_ => Gone(watch::channel(()).1),
		}
	}

	/// Tell the working turn of `conversation` what `trigger` says, when it is
	/// more from someone who asked that turn and the run still takes input.
	/// The ledger holds the trigger before the run is told, and the turn's
	/// record shows it as asked. A line with files is not told here:
	/// `Told::Fetch` says that [`Steers::join`] would tell it once they are
	/// saved for this run. `Told::Not` leaves everything as it was, and the
	/// trigger takes a turn of its own.
	pub fn tell(
		&self,
		ledger: &mut Ledger,
		store: &Store,
		conversation: &ConversationId,
		trigger: &Trigger,
	) -> Result<Told, Error> {
		let steers = self.open.borrow();
		let Some(steer) = steers.get(conversation) else {
			return Ok(Told::Not);
		};
		if !ledger.can_steer(steer.turn, trigger) {
			return Ok(Told::Not);
		}
		if !trigger.files.is_empty() {
			return Ok(Told::Fetch(steer.turn, steer.run));
		}
		let told = steer.told((store, conversation), trigger, Vec::new(), |turn| {
			ledger.steer(store, turn, trigger.clone())
		})?;
		Ok(if told.is_some() { Told::Yes } else { Told::Not })
	}

	/// Move `trigger`, the first line of the waiting turn `waiting`, into the
	/// working turn of `conversation` with `files`, what became of its files
	/// once fetched for the run `run`, and tell the run, as [`Steers::tell`]
	/// tells a line. Returns whether the waiting turn left the ledger with it.
	/// When the run has ended, the turn cannot take the line, or the run takes
	/// nothing more, the line keeps its waiting turn.
	pub fn join(
		&self,
		ledger: &mut Ledger,
		store: &Store,
		conversation: &ConversationId,
		run: Run,
		waiting: TurnId,
		(trigger, files): (&Trigger, Vec<Fetched>),
	) -> Result<bool, Error> {
		let told = match self.open.borrow().get(conversation) {
			Some(steer) if steer.run == run && ledger.can_steer_from(waiting, steer.turn, &trigger.event) => steer
				.told((store, conversation), trigger, files, |turn| {
					let failed = |code| {
						Err(Error::Storage(StorageError::Io(std::io::Error::from_raw_os_error(
							code,
						))))
					};
					if fault::fails(Fail::SteerWrite) {
						return failed(5);
					}
					if fault::fails(Fail::SteerRefused) {
						return failed(13);
					}
					ledger.steer_from(store, waiting, turn, &trigger.event)
				})?,
			_ => None,
		};
		Ok(told.unwrap_or(false))
	}
}

impl Steer {
	/// Tell the run `trigger` once the ledger write `hold` makes the turn hold
	/// it: remember the line, so the run's `fetch` finds it, send it with
	/// `files`, record them for the runs that follow, and show it as asked in
	/// the turn's record. A run that takes nothing more leaves everything as it
	/// was, and so does a write that fails.
	fn told<T>(
		&self,
		(store, conversation): (&Store, &ConversationId),
		trigger: &Trigger,
		files: Vec<Fetched>,
		hold: impl FnOnce(TurnId) -> Result<T, Error>,
	) -> Result<Option<T>, Error> {
		let Ok(room) = self.said.try_reserve() else {
			return Ok(None);
		};
		let held = hold(self.turn)?;
		context::remember(store, conversation, std::slice::from_ref(trigger));
		room.send(prompt::said(trigger, &files));
		self.files.record(trigger, files);
		if let Some(feed) = &self.feed {
			feed.asked(&trigger.shown(), trigger.said.clone());
		}
		Ok(Some(held))
	}
}

/// What telling a working turn a line came to.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Told {
	/// The run was told, and the turn holds the line.
	Yes,
	/// The turn `.0` would take the line once its files are saved in the
	/// inbox of its run `.1`.
	Fetch(TurnId, Run),
	/// The line is not for the working turn, if there is one.
	Not,
}
