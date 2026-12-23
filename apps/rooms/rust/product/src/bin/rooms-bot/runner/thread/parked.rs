//! The threads that wait between their conversations' turns, at most
//! [`MAX_LIVE_THREADS`] of them. A thread past that bound, the one whose turn
//! ended longest ago, is let go and closes in its conversation's working
//! directory. The table also knows who else holds a stem's record: a thread
//! still closing, and a turn or a setting change running a process for it,
//! so a second process for the stem waits for the first.
use super::{Event, Live, MAX_LIVE_THREADS, Signal};
use crate::bot::rooms::{ConversationId, Handle, Scope};
use std::{cell::RefCell, collections::BTreeMap, rc::Rc};
use tokio::{
	sync::{Notify, watch},
	task::JoinHandle,
};

/// A live thread waiting for its conversation's next turn.
pub struct Parked {
	conversation: ConversationId,
	scope: Option<Scope>,
	/// The system prompt its session opened with.
	pub system: String,
	pub live: Live,
	/// The object the thread is shown as, which each turn on it links.
	pub shown: Option<Handle>,
	/// When its last turn ended, on the table's own clock.
	used: u64,
}

/// A thread let go of past the bound, still closing.
struct Closing {
	stem: String,
	conversation: ConversationId,
	task: JoinHandle<()>,
	ended: watch::Receiver<()>,
}

/// The threads waiting between turns, by the data stem of the conversation
/// scope each holds.
#[derive(Default)]
pub struct Threads {
	parked: BTreeMap<String, Parked>,
	/// Threads let go of past the bound, still closing in their
	/// conversations' working directories.
	closing: Vec<Closing>,
	/// Stems a turn or a setting change is starting or running a process
	/// for.
	opening: BTreeMap<String, Rc<Notify>>,
	clock: u64,
}

/// Who holds the record of a stem.
pub enum Holder {
	Vacant,
	Parked,
	/// A thread let go of is closing. The receiver closes when it has.
	Closing(watch::Receiver<()>),
	/// A turn or a setting change holds it. Notified when it lets go.
	Opening(Rc<Notify>),
}

impl Threads {
	/// The thread waiting for the turn of `stem`, when its process still
	/// runs.
	pub fn take(&mut self, stem: &str) -> Option<Parked> {
		let parked = self.parked.remove(stem)?;
		(!parked.live.task.is_finished()).then_some(parked)
	}

	/// Who holds the record of `stem`.
	pub fn holder(&self, stem: &str) -> Holder {
		if let Some(done) = self.opening.get(stem) {
			return Holder::Opening(done.clone());
		}
		// The receiver closes as the task ends, before the task reads as
		// finished, so a waiter that saw it close never finds it again.
		let closing = self
			.closing
			.iter()
			.find(|closing| closing.stem == stem && closing.ended.has_changed().is_ok());
		if let Some(closing) = closing {
			return Holder::Closing(closing.ended.clone());
		}
		if self.watch(stem).is_some() {
			return Holder::Parked;
		}
		Holder::Vacant
	}

	/// The watch of the thread parked for `stem`, when its process runs.
	pub fn watch(&self, stem: &str) -> Option<super::Watch> {
		self.parked
			.get(stem)
			.filter(|parked| !parked.live.task.is_finished())
			.map(|parked| parked.live.watch())
	}

	/// Hold `stem` until the guard drops.
	pub fn opening<'a>(threads: &'a RefCell<Threads>, stem: &str) -> Opening<'a> {
		let done = Rc::new(Notify::new());
		threads.borrow_mut().opening.insert(stem.to_owned(), done.clone());
		Opening {
			threads,
			stem: stem.to_owned(),
			done,
		}
	}

	/// Keep `live`, shown as `shown`, for the next turn of `stem`, and close
	/// the threads past [`MAX_LIVE_THREADS`] whose turns ended longest ago.
	pub fn put(
		&mut self,
		stem: String,
		conversation: ConversationId,
		scope: Option<Scope>,
		system: String,
		live: Live,
		shown: Option<Handle>,
	) {
		self.clock += 1;
		self.parked.insert(
			stem,
			Parked {
				conversation,
				scope,
				system,
				live,
				shown,
				used: self.clock,
			},
		);
		self.parked.retain(|_, parked| !parked.live.task.is_finished());
		self.closing.retain(|closing| !closing.task.is_finished());
		while self.parked.len() > MAX_LIVE_THREADS {
			let Some(oldest) = self
				.parked
				.iter()
				.min_by_key(|(_, parked)| parked.used)
				.map(|(stem, _)| stem.clone())
			else {
				break;
			};
			if let Some(parked) = self.parked.remove(&oldest) {
				self.let_go(oldest, parked.conversation, parked.live);
			}
		}
	}

	/// Park a thread for `stem`, opened with no instructions, that answers
	/// nothing. Its process ends once what this returns drops.
	#[cfg(all(test, feature = "test-support"))]
	pub fn park_silent(&mut self, stem: &str, conversation: ConversationId) -> impl Sized + use<> {
		let (publisher, events) = super::Publisher::channel();
		let (commands, mut commanded) = tokio::sync::mpsc::unbounded_channel();
		let (reports, reported) = watch::channel(super::Reported::default());
		let (exit, ended) = watch::channel(());
		let task = tokio::spawn(async move { while commanded.recv().await.is_some() {} });
		let live = Live {
			commands,
			events,
			reported,
			task,
			ended,
		};
		self.put(stem.to_owned(), conversation, None, String::new(), live, None);
		(publisher, reports, exit)
	}

	/// Let go of the thread parked for `stem`, so it closes as a thread past
	/// the bound does. Whether one was parked.
	pub fn let_go_parked(&mut self, stem: &str) -> bool {
		let Some(parked) = self.parked.remove(stem) else {
			return false;
		};
		self.let_go(stem.to_owned(), parked.conversation, parked.live);
		true
	}

	/// Let go of `live`, the process of `stem`: it closes on its own, and
	/// the stem reads closing until it has. A parked thread past the bound,
	/// one a check-in sets aside, and a reopened process nothing kept
	/// ([`Unkept`]) come here. A turn cancelled with its process, as the
	/// bot's stop grace cancels one, drops its [`Live`] instead, which closes
	/// the process as this does but leaves the stem unmarked.
	fn let_go(&mut self, stem: String, conversation: ConversationId, live: Live) {
		self.closing.push(Closing {
			stem,
			conversation,
			ended: live.ended.clone(),
			task: live.release(),
		});
	}

	/// The conversations whose threads still run, which must keep their
	/// working directories.
	pub fn conversations(&self) -> impl Iterator<Item = &ConversationId> {
		let parked = self
			.parked
			.values()
			.map(|parked| (&parked.conversation, &parked.live.task));
		let closing = self
			.closing
			.iter()
			.map(|closing| (&closing.conversation, &closing.task));
		parked
			.chain(closing)
			.filter(|(_, task)| !task.is_finished())
			.map(|(conversation, _)| conversation)
	}

	/// Let go of every thread, so each closes, and hand back what finishes
	/// once they all have.
	pub fn close_all(&mut self) -> Vec<JoinHandle<()>> {
		let mut all: Vec<_> = std::mem::take(&mut self.closing)
			.into_iter()
			.map(|closing| closing.task)
			.collect();
		all.extend(
			std::mem::take(&mut self.parked)
				.into_values()
				.map(|parked| parked.live.release()),
		);
		all
	}
}

/// A stem held while a turn or a setting change starts or runs its process.
pub struct Opening<'a> {
	threads: &'a RefCell<Threads>,
	stem: String,
	done: Rc<Notify>,
}

impl Drop for Opening<'_> {
	fn drop(&mut self) {
		self.threads.borrow_mut().opening.remove(&self.stem);
		self.done.notify_waiters();
	}
}

/// A process started for a stem that nothing keeps yet. Dropped, by a
/// return or by a timeout that cancels its holder, it is let go of as a
/// thread past the bound is, so a turn for the stem waits until it is gone.
pub struct Unkept<'a> {
	threads: &'a RefCell<Threads>,
	stem: String,
	conversation: ConversationId,
	scope: Option<Scope>,
	live: Option<Live>,
}

/// The result of waiting for the provider to confirm an idle resume.
pub enum ResumeFailure {
	Missing(String),
	Unconfirmed(String),
}

impl<'a> Unkept<'a> {
	pub fn new(
		threads: &'a RefCell<Threads>,
		stem: &str,
		conversation: ConversationId,
		scope: Option<Scope>,
		live: Live,
	) -> Self {
		Self {
			threads,
			stem: stem.to_owned(),
			conversation,
			scope,
			live: Some(live),
		}
	}

	/// The same provider signals a message turn hears also settle an idle resume.
	/// Reports such as settings can arrive before the provider answers the resume.
	pub async fn resumed(&mut self, expected: &str) -> Result<(), ResumeFailure> {
		let Some(live) = self.live.as_mut() else {
			return Err(ResumeFailure::Unconfirmed("the reopened process was released".into()));
		};
		while let Some(event) = live.events.recv().await {
			match event {
				Event::Signals(signals, _) => {
					let mut accepted = false;
					for signal in signals {
						match signal {
							Signal::Session(id) if id == expected => accepted = true,
							Signal::Session(_) => {
								return Err(ResumeFailure::Unconfirmed(
									"the adapter opened a different session".into(),
								));
							}
							Signal::ResumeMissing { session, detail } if session == expected => {
								return Err(ResumeFailure::Missing(detail));
							}
							Signal::Failure(kind, detail) => {
								return Err(ResumeFailure::Unconfirmed(kind.logged(&detail)));
							}
							_ => {}
						}
					}
					if accepted {
						return Ok(());
					}
				}
				Event::Ended(_) => break,
				_ => {}
			}
		}
		Err(ResumeFailure::Unconfirmed(
			"the agent ended before confirming the resume".into(),
		))
	}

	/// The provider confirmed the session it created while opening this
	/// process. Fresh sessions use the same ordered handshake as shared turns:
	/// the provider waits for this receipt before it can observe later work.
	pub async fn opened(&mut self) -> Result<(String, tokio::sync::oneshot::Sender<()>), String> {
		let Some(live) = self.live.as_mut() else {
			return Err("the prepared agent was released".into());
		};
		while let Some(event) = live.events.recv().await {
			match event {
				Event::SessionOpened(id, receipt) => {
					return Ok((id, receipt));
				}
				Event::Signals(signals, _) => {
					if let Some(Signal::Failure(kind, detail)) =
						signals.into_iter().find(|signal| matches!(signal, Signal::Failure(..)))
					{
						return Err(kind.logged(&detail));
					}
				}
				Event::Ended(_) => break,
				_ => {}
			}
		}
		Err("the agent ended before confirming its new session".into())
	}

	/// Keep the process for the stem's next turn, as [`Threads::put`] does,
	/// with the system prompt its session opened with.
	pub fn park(mut self, system: String, shown: Option<Handle>) {
		if let Some(live) = self.live.take() {
			let stem = std::mem::take(&mut self.stem);
			let conversation = self.conversation.clone();
			self.threads
				.borrow_mut()
				.put(stem, conversation, self.scope.take(), system, live, shown);
		}
	}
}

impl Drop for Unkept<'_> {
	fn drop(&mut self) {
		if let Some(live) = self.live.take() {
			let conversation = self.conversation.clone();
			self.threads
				.borrow_mut()
				.let_go(std::mem::take(&mut self.stem), conversation, live);
		}
	}
}

/// Wait until nobody but a parked thread holds `stem`. Each wait is bounded
/// by its holder: a close by its grace, a turn by its deadline, and a reopen
/// by its own timeouts. A `Notified` made before the guard drops is woken by
/// it, and nothing runs between reading the holder and that wait.
pub async fn vacated(threads: &RefCell<Threads>, stem: &str, scope: Option<&Scope>) {
	loop {
		let holder = threads.borrow().holder(stem);
		match holder {
			// A replaced callback keeps the workspace stem, never the process.
			Holder::Parked if threads.borrow().parked[stem].scope.as_ref() != scope => {
				threads.borrow_mut().let_go_parked(stem);
			}
			Holder::Vacant | Holder::Parked => return,
			Holder::Closing(mut ended) => while ended.changed().await.is_ok() {},
			Holder::Opening(done) => done.notified().await,
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::bot::runner::thread::{Command, Live, events::Publisher};
	use std::time::Duration;

	#[tokio::test]
	async fn an_opening_stem_is_held_until_its_guard_drops() {
		let threads = RefCell::new(Threads::default());
		let opening = Threads::opening(&threads, "s");
		let Holder::Opening(done) = threads.borrow().holder("s") else {
			panic!("an opening stem is held");
		};
		let notified = done.notified();
		drop(opening);
		tokio::time::timeout(Duration::from_secs(1), notified)
			.await
			.expect("dropping the guard notifies its waiters");
		assert!(matches!(threads.borrow().holder("s"), Holder::Vacant));
		tokio::time::timeout(Duration::from_secs(1), vacated(&threads, "s", None))
			.await
			.expect("a vacant stem is not waited on");
	}

	#[tokio::test]
	async fn a_replacement_inbox_waits_for_the_original_worker_to_exit() {
		let scope = |generation: u64| {
			serde_json::from_value::<Scope>(serde_json::json!({
				"kind": "direct", "conversation": "dm",
				"grant": "8".repeat(64), "target": "9".repeat(64),
				"direct_inbox": format!("{:016x}{generation:016x}", 12_u64),
			}))
			.unwrap()
		};
		let threads = RefCell::new(Threads::default());
		let (_, events) = Publisher::channel();
		let (commands, mut incoming) = tokio::sync::mpsc::unbounded_channel::<Command>();
		let (_, reported) = watch::channel(crate::bot::runner::thread::Reported::default());
		let (exit, ended) = watch::channel(());
		let task = tokio::spawn(async move {
			assert!(incoming.recv().await.is_none());
			drop(exit);
		});
		let live = Live {
			commands,
			events,
			reported,
			task,
			ended,
		};
		threads.borrow_mut().put(
			"s".into(),
			ConversationId::new("dm"),
			Some(scope(1)),
			String::new(),
			live,
			None,
		);
		vacated(&threads, "s", Some(&scope(1))).await;
		assert!(threads.borrow().watch("s").is_some());
		tokio::time::timeout(Duration::from_secs(1), vacated(&threads, "s", Some(&scope(2))))
			.await
			.unwrap();
		assert!(matches!(threads.borrow().holder("s"), Holder::Vacant));
	}

	#[tokio::test]
	async fn a_prepared_session_acknowledges_the_provider_handshake() {
		let threads = RefCell::new(Threads::default());
		let (publisher, events) = Publisher::channel();
		let (commands, _command_rx) = tokio::sync::mpsc::unbounded_channel::<Command>();
		let (_reported, reported_rx) = watch::channel(crate::bot::runner::thread::Reported::default());
		let (_ended_tx, ended) = watch::channel(());
		let live = Live {
			commands,
			events,
			reported: reported_rx,
			task: tokio::spawn(async {}),
			ended,
		};
		let mut process = Unkept::new(&threads, "s", ConversationId::new("dm"), None, live);
		let (receipt, confirmed) = tokio::sync::oneshot::channel();
		publisher
			.tell(Event::SessionOpened("provider-session".into(), receipt))
			.await;
		let (session, receipt) = process.opened().await.expect("new session");
		assert_eq!(session, "provider-session");
		receipt.send(()).expect("provider is waiting for persistence");
		tokio::time::timeout(Duration::from_secs(1), confirmed)
			.await
			.expect("preparation releases the provider after recording the session")
			.expect("the handshake receipt is sent");
	}
}
