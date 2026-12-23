//! Telling a working turn what its asker said next. A turn whose harness
//! reads messages is open to this while its run takes input, and a line from
//! someone who asked it then joins the turn in the ledger and is said to the
//! harness, where it would otherwise wait for a turn of its own.
//!
//! The ledger keeps the line with the turn's other triggers, so a run that
//! follows this one, after a failure or a restart, is asked it with the rest.
//! A line with files waits in a turn of its own while the loop saves them in
//! the working turn's directory (`intake.rs`), and moves into the working turn
//! once they are saved. What became of the files of a line the run was told
//! outlasts the run ([`Open::keeping`]), because a run that follows it in the
//! same attempt reads the same inbox. The files of a line whose run ended first
//! die with its place here, and the line keeps its own turn, which fetches them
//! again.
use super::feed::Feed;
use crate::bot::{
	classify::{Seq, Trigger},
	context,
	error::Error,
	fault::{self, Fail},
	inbox::Fetched,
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

/// What became of the files of a turn's lines, by line.
pub type Files = BTreeMap<Seq, Vec<Fetched>>;

struct Steer {
	turn: TurnId,
	run: Run,
	said: mpsc::Sender<String>,
	feed: Option<Rc<Feed>>,
	/// The files saved in this run's inbox for lines not told yet, by line.
	saved: Files,
	/// Where the files of a line go once it is told.
	told: Rc<RefCell<Files>>,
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

impl Open<'_> {
	/// Keep the files of each line this run is told in `files`, which outlasts
	/// the run.
	pub fn keeping(self, files: Rc<RefCell<Files>>) -> Self {
		if let Some(steer) = self.steers.open.borrow_mut().get_mut(self.conversation)
			&& steer.run == self.run
		{
			steer.told = files;
		}
		self
	}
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
		let run = Run(self.runs.get());
		self.runs.set(run.0.wrapping_add(1));
		let steer = Steer {
			turn,
			run,
			said,
			feed,
			saved: Files::new(),
			told: Rc::default(),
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

	/// Keep `files`, what became of the files of line `seq`, for the run `run`
	/// of `conversation` fetched them for. Once that run has ended they name
	/// nothing in the next run's inbox, so they are dropped.
	pub fn keep(&self, conversation: &ConversationId, run: Run, seq: Seq, files: Vec<Fetched>) {
		if let Some(steer) = self.open.borrow_mut().get_mut(conversation)
			&& steer.run == run
		{
			steer.saved.insert(seq, files);
		}
	}

	/// Whether files saved for line `seq` of `conversation` are kept.
	#[cfg(test)]
	pub fn keeps(&self, conversation: &ConversationId, seq: Seq) -> bool {
		self.open
			.borrow()
			.get(conversation)
			.is_some_and(|steer| steer.saved.contains_key(&seq))
	}

	/// Line `seq` of `conversation` left its lane without being told, so the
	/// files saved for it are let go.
	pub fn left(&self, conversation: &ConversationId, seq: Seq) {
		if let Some(steer) = self.open.borrow_mut().get_mut(conversation) {
			steer.saved.remove(&seq);
		}
	}

	/// Tell the working turn of `conversation` what `trigger` says, when it is
	/// more from someone who asked that turn and the run still takes input.
	/// The ledger holds the trigger before the run is told, and the turn's
	/// record shows it as asked. A line with files is not told until they are
	/// saved for this run: `Told::Fetch` says the line would be told if they
	/// were, which [`Steers::join`] does. `Told::Not` leaves everything as it
	/// was, and the trigger takes a turn of its own.
	pub fn tell(
		&self,
		ledger: &mut Ledger,
		store: &Store,
		conversation: &ConversationId,
		trigger: &Trigger,
	) -> Result<Told, Error> {
		let mut steers = self.open.borrow_mut();
		let Some(steer) = steers.get_mut(conversation) else {
			return Ok(Told::Not);
		};
		if !ledger.can_steer(steer.turn, trigger) {
			return Ok(Told::Not);
		}
		if !trigger.files.is_empty() && !steer.saved.contains_key(&trigger.seq) {
			return Ok(Told::Fetch(steer.turn, steer.run));
		}
		let told = steer.told((store, conversation), trigger, |turn| {
			ledger.steer(store, turn, trigger.clone())
		})?;
		Ok(if told.is_some() { Told::Yes } else { Told::Not })
	}

	/// Move `trigger`, the first line of the waiting turn `waiting`, into the
	/// working turn of `conversation` once its files are kept for the run
	/// `run` ([`Steers::keep`]), and tell the run, as [`Steers::tell`] tells a
	/// line. Returns whether the waiting turn left the ledger with it. When
	/// the run has ended, the turn cannot take the line, or the run takes
	/// nothing more, the files are let go and the line keeps its waiting turn.
	pub fn join(
		&self,
		ledger: &mut Ledger,
		store: &Store,
		conversation: &ConversationId,
		run: Run,
		waiting: TurnId,
		trigger: &Trigger,
	) -> Result<bool, Error> {
		let told = match self.open.borrow_mut().get_mut(conversation) {
			Some(steer) if steer.run == run && ledger.can_steer_from(waiting, steer.turn, &trigger.event) => steer
				.told((store, conversation), trigger, |turn| {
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
				}),
			_ => Ok(None),
		};
		if !matches!(told, Ok(Some(_))) {
			self.left(conversation, trigger.seq);
		}
		Ok(told?.unwrap_or(false))
	}
}

impl Steer {
	/// Tell the run `trigger` once the ledger write `hold` makes the turn hold
	/// it: remember the line, so the run's `fetch` finds it, send it with the
	/// files kept for it, keep them past the run ([`Open::keeping`]), and show
	/// it as asked in the turn's record. A run that takes nothing more leaves
	/// everything as it was, and so does a write that fails.
	fn told<T>(
		&mut self,
		(store, conversation): (&Store, &ConversationId),
		trigger: &Trigger,
		hold: impl FnOnce(TurnId) -> Result<T, Error>,
	) -> Result<Option<T>, Error> {
		let Ok(room) = self.said.try_reserve() else {
			return Ok(None);
		};
		let held = hold(self.turn)?;
		context::remember(store, conversation, std::slice::from_ref(trigger));
		let fetched = self.saved.remove(&trigger.seq).unwrap_or_default();
		room.send(prompt::said(trigger, &fetched));
		self.told.borrow_mut().insert(trigger.seq, fetched);
		if let Some(feed) = &self.feed {
			feed.asked(&trigger.text, trigger.said.clone());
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
