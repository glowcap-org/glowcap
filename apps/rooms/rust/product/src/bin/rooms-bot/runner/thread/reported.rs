//! What a held harness reports of its thread rather than of a turn, kept
//! for whoever shows the thread. The task that holds the process keeps the
//! latest report in every phase, between turns as during one, and a
//! [`Watch`] reads it from outside the turns. A report replaces what it
//! names, so a reader that falls behind reads only the latest of each. A
//! setting change waits for the harness's answer under its request id, and
//! the settings members chose go to the bot to keep with the session.
use super::{Command, Live};
use crate::harness::{Choices, Signal, Thread};
use rooms_application::agents::thread::{
	Change, Command as Offered, Context, Set, Setting, Thread as Shown, check_commands,
};
use std::collections::BTreeMap;
use tokio::sync::{mpsc, oneshot, watch};

/// What the harness last reported of its thread.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Reported {
	offer: bool,
	settings: Option<Vec<Setting>>,
	commands: Option<Vec<Offered>>,
	/// No update, an explicit clear, or a complete reading.
	pub(super) context: Option<Option<Context>>,
}

impl Reported {
	/// Take what one report says. The harness reports no controls, no turns,
	/// no end, and no thread word, which are the bot's to decide.
	pub(super) fn take(&mut self, change: Change) {
		match change {
			Change::Settings(settings) => self.settings = Some(settings),
			Change::Commands(commands) => self.commands = Some(commands),
			Change::Context(context) => self.context = Some(context),
			Change::Control(_) | Change::Turn(_) | Change::Word(_) | Change::End(_) => {}
		}
	}

	/// Route against the provider even while the host is publishing an older
	/// snapshot. Missing or refused lists leave the standing commands intact.
	pub fn offers(&self, shown: &Shown, name: &str) -> bool {
		self.commands
			.as_deref()
			.filter(|commands| check_commands(commands).is_ok())
			.unwrap_or_else(|| shown.commands())
			.iter()
			.any(|command| command.name == name)
	}

	/// Project fields the provider has reported against what a view already
	/// holds. A replacement worker can report an empty list explicitly.
	pub fn changes(&self, shown: &Shown) -> Vec<Change> {
		let mut changes = Vec::new();
		// An empty list also confirms that a prepared agent offers no settings.
		if shown.setup() && !self.offer {
			changes.push(Change::Settings(self.settings.clone().unwrap_or_default()));
		} else if let Some(settings) = &self.settings
			&& settings.as_slice() != shown.settings()
		{
			changes.push(Change::Settings(settings.clone()));
		}
		if let Some(commands) = &self.commands
			&& commands.as_slice() != shown.commands()
		{
			changes.push(Change::Commands(commands.clone()));
		}
		if let Some(context) = self.context
			&& context != shown.context()
		{
			changes.push(Change::Context(context));
		}
		changes
	}
}

/// Why a setting did not change.
#[derive(Debug, PartialEq, Eq)]
pub enum Unset {
	/// The session cannot take a change now: it is not open, or it waits on
	/// as many changes as it takes.
	NotNow,
	/// The harness refused the change, in its own words.
	Refused(String),
	/// The process ended, or its session was closing, before the request
	/// could be sent to it.
	Unsent(Set),
	/// The request was queued and its owner ended without settling it.
	Unanswered,
}

/// What the task that holds the process keeps of the thread: the latest
/// report, the changes that wait for the harness's answer, and where the
/// settings members chose go.
pub(super) struct Kept {
	reported: watch::Sender<Reported>,
	asked: BTreeMap<u64, oneshot::Sender<Result<(), Unset>>>,
	chosen: Choices,
}

impl Kept {
	pub(super) fn new(reported: watch::Sender<Reported>, chosen: Choices) -> Self {
		Self {
			reported,
			asked: BTreeMap::new(),
			chosen,
		}
	}

	/// Keep what `signals` report of the thread and settle the changes they
	/// answer, and hand back the rest, which are the turn's.
	pub(super) fn keep(&mut self, signals: Vec<Signal>) -> Vec<Signal> {
		let mut turn = Vec::with_capacity(signals.len());
		for signal in signals {
			match signal {
				Signal::Thread(change) => self.reported.send_modify(|reported| reported.take(change)),
				Signal::Chosen { session, chosen } => self.chosen.tell(session, chosen),
				Signal::SetAnswer { request, outcome } => {
					if let Some(settled) = self.asked.remove(&request) {
						// tolerant: a caller that stopped waiting was answered
						// by its own deadline.
						let _ = settled.send(outcome.map_err(Unset::Refused));
					}
				}
				signal => turn.push(signal),
			}
		}
		turn
	}

	/// The line that asks for a change, when the session takes it as
	/// `asked`, which then waits under its request id. A change the session
	/// cannot take now is refused at once.
	pub(super) fn ask(
		&mut self,
		asked: Option<(u64, String)>,
		settled: oneshot::Sender<Result<(), Unset>>,
	) -> Option<String> {
		let Some((request, line)) = asked else {
			// tolerant: a caller that stopped waiting needs no answer.
			let _ = settled.send(Err(Unset::NotNow));
			return None;
		};
		self.asked.insert(request, settled);
		Some(line)
	}

	/// The changes whose caller stopped waiting, removed.
	pub(super) fn lapsed(&mut self) -> Vec<u64> {
		let lapsed: Vec<u64> = self
			.asked
			.iter()
			.filter(|(_, settled)| settled.is_closed())
			.map(|(request, _)| *request)
			.collect();
		for request in &lapsed {
			self.asked.remove(request);
		}
		lapsed
	}

	/// The lines that change a setting as `set` asks, after those that
	/// withdraw the changes whose caller stopped waiting, so a change nobody
	/// waits for holds no place.
	pub(super) fn set(
		&mut self,
		thread: &mut dyn Thread,
		set: &Set,
		settled: oneshot::Sender<Result<(), Unset>>,
	) -> Vec<String> {
		let mut lines: Vec<String> = self
			.lapsed()
			.into_iter()
			.filter_map(|request| thread.withdraw_set(request))
			.collect();
		lines.extend(self.ask(thread.set(set), settled));
		lines
	}
}

/// A view of one held thread from outside its turns: what it reports, and
/// the way to change its settings. The report ends once the process does. A
/// view does not keep the process: it closes when its [`Live`] handle does,
/// however many views remain.
#[derive(Clone)]
pub struct Watch {
	pub reported: watch::Receiver<Reported>,
	commands: mpsc::WeakUnboundedSender<Command>,
}

impl Watch {
	#[cfg(all(test, feature = "test-support"))]
	pub(crate) fn reporting_for_test(change: Change) -> (Self, watch::Sender<Reported>) {
		let mut initial = Reported::default();
		initial.take(change);
		Self::channel(initial)
	}

	#[cfg(all(test, feature = "test-support"))]
	pub(crate) fn closed_for_test() -> Self {
		Self::channel(Reported::default()).0
	}

	/// A published invitation has no process to hold or settings to report.
	pub fn offer() -> Self {
		Self::channel(Reported {
			offer: true,
			..Reported::default()
		})
		.0
	}

	pub fn is_offer(&self) -> bool {
		self.reported.borrow().offer
	}

	fn channel(initial: Reported) -> (Self, watch::Sender<Reported>) {
		let (report, reported) = watch::channel(initial);
		let (commands, _) = mpsc::unbounded_channel();
		(
			Self {
				reported,
				commands: commands.downgrade(),
			},
			report,
		)
	}

	/// Ask the harness to change a setting, and wait for its answer. A made
	/// change shows in what it reports before the answer comes back.
	pub async fn set(&self, set: Set) -> Result<(), Unset> {
		let (settled, answer) = oneshot::channel();
		let Some(commands) = self.commands.upgrade() else {
			return Err(Unset::Unsent(set));
		};
		if let Err(mpsc::error::SendError(Command::Set { set, .. })) = commands.send(Command::Set { set, settled }) {
			return Err(Unset::Unsent(set));
		}
		drop(commands);
		answer.await.unwrap_or(Err(Unset::Unanswered))
	}
}

impl Live {
	pub fn watch(&self) -> Watch {
		Watch {
			reported: self.reported.clone(),
			commands: self.commands.downgrade(),
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use rooms_application::agents::thread::{SetValue, Value};
	use rooms_application::live::Live as _;

	#[test]
	fn a_rebound_view_keeps_unreported_fields_and_applies_explicit_clears() {
		let mut shown = Shown::new("agent".into(), None).unwrap();
		shown
			.apply(Change::Settings(vec![Setting {
				id: "used".into(),
				name: "Used".into(),
				value: Value::Toggle(true),
			}]))
			.unwrap();
		shown
			.apply(Change::Commands(vec![Offered {
				name: "review".into(),
				description: "Review the workspace".into(),
				hint: None,
			}]))
			.unwrap();

		shown
			.apply(Change::Context(Some(Context { used: 8, size: 16 })))
			.unwrap();

		let mut rebound = Reported::default();
		assert!(rebound.changes(&shown).is_empty());
		let cleared = [
			Change::Settings(Vec::new()),
			Change::Commands(Vec::new()),
			Change::Context(None),
		];
		for change in cleared.clone() {
			rebound.take(change);
		}
		assert_eq!(rebound.changes(&shown), cleared);
		for change in cleared {
			shown.apply(change).unwrap();
		}
		assert!(rebound.changes(&shown).is_empty());
	}

	#[test]
	fn a_dropped_waiter_lapses() {
		let (reported, _) = watch::channel(Reported::default());
		let mut kept = Kept::new(reported, Choices::default());
		let (settled, answer) = oneshot::channel();
		kept.ask(Some((7, "line".into())), settled);
		assert_eq!(kept.lapsed(), Vec::<u64>::new(), "a change someone waits for stands");
		drop(answer);
		assert_eq!(kept.lapsed(), [7]);
		assert_eq!(kept.lapsed(), Vec::<u64>::new(), "a change lapses once");
	}

	#[tokio::test]
	async fn only_unread_setting_changes_can_be_retried() {
		let (commands, mut incoming) = mpsc::unbounded_channel();
		let (_, reported) = watch::channel(Reported::default());
		let watch = Watch {
			commands: commands.downgrade(),
			reported,
		};
		let set = || Set {
			id: "used".into(),
			value: SetValue::Toggle(true),
		};

		let (result, ()) = tokio::join!(watch.set(set()), async {
			let Some(Command::Set { settled, .. }) = incoming.recv().await else {
				panic!("the owner did not receive the setting change");
			};
			drop(settled);
		});
		assert_eq!(result, Err(Unset::Unanswered));

		// Poll the sender first so exit finds the setting behind another command.
		commands.send(Command::Cancel { only_waiting: true }).unwrap();
		let (queued, ()) = tokio::join!(biased; watch.set(set()), async {
			assert_eq!(incoming.len(), 2);
			super::super::close_commands(incoming).await;
		});
		assert_eq!(queued, Err(Unset::Unsent(set())));
		assert_eq!(watch.set(set()).await, Err(Unset::Unsent(set())));
	}
}
