//! The receipts a sender inside this session waits to read back. A sender
//! holds an [`Awaiting`] for its operation from before it submits until it has
//! read what it needs, and dropping that guard ends the wait. When a receipt
//! leaves the replay window while a sender waits on it, the session records
//! what it would have answered for that receipt (`receipts::left`), and the
//! sender reads that answer instead. The waits end with the process, so this
//! owner is in memory only.
use glowcap::Argument;
use rooms_glowcap::client::{
	Deadline, Error,
	workspace::{self, Command, EffectStatus},
};
use std::{borrow::Borrow, cell::RefCell, collections::BTreeMap, rc::Rc};

/// What the session answered for a receipt as it left the replay window:
/// its `effect-status` reply and, when it has one, its `effect-result` reply.
#[derive(Clone)]
pub(super) struct Answer {
	pub(super) status: Argument,
	pub(super) result: Option<Argument>,
}

/// How many guards wait on one operation, and the answer recorded when its
/// receipt left.
struct Wait {
	guards: usize,
	answer: Option<Answer>,
}

/// Each awaited operation id and its wait.
#[derive(Default)]
pub(super) struct Awaited(RefCell<BTreeMap<String, Wait>>);

impl Awaited {
	/// Whether a sender waits on receipt `id`.
	pub(super) fn contains(&self, id: &str) -> bool {
		self.0.borrow().contains_key(id)
	}

	/// Keep `answer` for the senders waiting on receipt `id`, which left the
	/// replay window. Nothing is kept when nobody waits on it.
	pub(super) fn record(&self, id: &str, answer: Answer) {
		if let Some(wait) = self.0.borrow_mut().get_mut(id) {
			wait.answer = Some(answer);
		}
	}

	/// Wait on receipt `id` until the returned guard drops.
	pub(super) fn wait(self: &Rc<Self>, id: &str) -> Awaiting {
		let mut waits = self.0.borrow_mut();
		let wait = waits.entry(id.to_owned()).or_insert(Wait {
			guards: 0,
			answer: None,
		});
		wait.guards = wait.guards.saturating_add(1);
		Awaiting {
			owner: Rc::clone(self),
			id: id.to_owned(),
		}
	}
}

/// One sender's wait on one receipt. Dropping it ends the wait.
pub(super) struct Awaiting {
	owner: Rc<Awaited>,
	id: String,
}

impl Awaiting {
	/// The answer recorded when this receipt left the replay window, if it has.
	fn answer(&self) -> Option<Answer> {
		self.owner.0.borrow().get(&self.id).and_then(|wait| wait.answer.clone())
	}
}

/// A command a sender inside the session submits, held as `C` (the command
/// itself, or an operation that borrows as one), with its wait on the
/// command's receipt. The sender reads how the command settled through here,
/// so it reads the recorded answer once the receipt has left. Room and
/// directory acquisition read the result from the command itself, because a
/// result that retains fields keeps its receipt until it is adopted. Dropping
/// this value ends the wait.
pub(super) struct Sent<C> {
	command: C,
	awaiting: Awaiting,
}

impl<C> Sent<C> {
	pub(super) fn new(command: C, awaiting: Awaiting) -> Self {
		Self { command, awaiting }
	}

	pub(super) fn command(&self) -> &C {
		&self.command
	}

	/// How the command settled, as `effect-status` answers it, read as
	/// [`Sent::read`] describes.
	pub(super) async fn status<D: Deadline + 'static>(&self) -> Result<EffectStatus, Error>
	where
		C: Borrow<Command<D>>,
	{
		self.read(
			|answer| Some(EffectStatus::read(&answer.status)),
			self.command.borrow().status(),
		)
		.await
	}

	/// The command's result, as `effect-result` answers it, read as
	/// [`Sent::read`] describes.
	pub(super) async fn result<D: Deadline + 'static>(&self) -> Result<Argument, Error>
	where
		C: Borrow<Command<D>>,
	{
		self.read(
			|answer| answer.result.map(workspace::effect_result),
			self.command.borrow().result(),
		)
		.await
	}

	/// Read from the answer recorded when the receipt left the replay window,
	/// or else from the receipt by `live`. The receipt can leave while that
	/// read is in flight, which refuses it, so a failed read checks for a
	/// recorded answer again and uses it. With none, the read's own failure
	/// returns unchanged.
	async fn read<T>(
		&self,
		recorded: impl Fn(Answer) -> Option<Result<T, Error>>,
		live: impl Future<Output = Result<T, Error>>,
	) -> Result<T, Error> {
		if let Some(read) = self.awaiting.answer().and_then(&recorded) {
			return read;
		}
		match live.await {
			Err(error) => self.awaiting.answer().and_then(&recorded).unwrap_or(Err(error)),
			read => read,
		}
	}
}

impl Drop for Awaiting {
	fn drop(&mut self) {
		let mut waits = self.owner.0.borrow_mut();
		let Some(wait) = waits.get_mut(&self.id) else {
			return;
		};
		wait.guards = wait.guards.saturating_sub(1);
		if wait.guards == 0 {
			waits.remove(&self.id);
		}
	}
}

#[cfg(test)]
mod tests {
	use super::{Answer, Awaited};
	use std::rc::Rc;

	#[test]
	fn an_id_and_its_answer_stay_until_the_last_guard_drops() {
		let awaited = Rc::new(Awaited::default());
		let answer = || Answer {
			status: "committed".into(),
			result: Some("null".into()),
		};
		awaited.record("op", answer());
		assert!(!awaited.contains("op"), "nothing is kept when nobody waits");
		let first = awaited.wait("op");
		assert!(first.answer().is_none(), "the receipt has not left");
		let second = awaited.wait("op");
		assert!(awaited.contains("op"));
		assert!(!awaited.contains("other"));
		awaited.record("op", answer());
		assert!(
			first
				.answer()
				.is_some_and(|answer| answer.status.as_str() == Some("committed")),
			"every guard reads the recorded answer"
		);
		drop(first);
		assert!(
			awaited.contains("op") && second.answer().is_some(),
			"a second guard on the same id keeps the wait and its answer"
		);
		drop(second);
		assert!(!awaited.contains("op"));
		let next = awaited.wait("op");
		assert!(next.answer().is_none(), "the answer went with the last guard");
	}

	/// What a live `effect-result` read of a receipt gives.
	#[derive(Debug)]
	enum Read {
		Data(&'static str),
		Refused(&'static str),
		Unknown(&'static str),
	}

	/// A receipt that leaves the replay window answers its waiting sender as a
	/// live read of it would: the status `effect-status` reads, and the data or
	/// refusal `effect-result` reads, a refusal keeping its reason.
	#[test]
	fn a_recorded_answer_reads_as_the_receipt_would() {
		use crate::session::managed::{content::receipts, records};
		use rooms_application::{
			content::session::{
				custody::{self, Disposition, Outcome},
				effects::RELEASED_UNKNOWN,
			},
			fields::{List, Text},
		};
		use rooms_glowcap::client::{
			Error,
			workspace::{self, EffectStatus},
		};
		use std::num::NonZeroU64;
		let reason = |text: &str| Text::new(text.into()).unwrap();
		let refusal = "nick-taken: occupied";
		for (disposition, outcome, status, read) in [
			(
				Disposition::Held,
				Outcome::Committed {
					result: Text::new("null".into()).unwrap(),
					retained: List::default(),
				},
				EffectStatus::Committed,
				Read::Data("null"),
			),
			(
				Disposition::Released,
				Outcome::Unknown {
					reason: reason(RELEASED_UNKNOWN),
				},
				EffectStatus::Unknown,
				Read::Unknown(RELEASED_UNKNOWN),
			),
			(
				Disposition::Held,
				Outcome::KnownAbsent,
				EffectStatus::Unsent,
				Read::Data("unsent"),
			),
			(
				Disposition::Held,
				Outcome::Refused {
					reason: reason(refusal),
				},
				EffectStatus::Unsent,
				Read::Refused(refusal),
			),
			(
				Disposition::Held,
				Outcome::Unknown {
					reason: reason("answer lost"),
				},
				EffectStatus::Unknown,
				Read::Unknown("answer lost"),
			),
		] {
			let receipt = custody::EffectReceipt::<records::Metadata> {
				operation: Text::new("op".into()).unwrap(),
				disposition,
				outgoing: None,
				introduction: None,
				canonical_intent: Text::new("[]".into()).unwrap(),
				resource_generation: NonZeroU64::MIN,
				source: custody::Held {
					key: custody::FieldKey::new(NonZeroU64::MIN, NonZeroU64::MIN),
					reference: records::Location { page: 1, field: 1 },
				},
				targets: List::default(),
				outcome,
			};
			let answer = receipts::left(&receipt).unwrap();
			assert_eq!(EffectStatus::read(&answer.status).unwrap(), status, "{read:?}");
			let result = workspace::effect_result(answer.result.expect("a recorded result"));
			match (&read, &result) {
				(Read::Data(data), Ok(value)) => assert_eq!(value.as_str(), Some(*data)),
				(Read::Refused(expected), Err(Error::RefusedObservation(reason)))
				| (Read::Unknown(expected), Err(Error::Observation(reason))) => assert_eq!(reason, expected),
				_ => panic!("{read:?} read back as {result:?}"),
			}
		}
	}
}
