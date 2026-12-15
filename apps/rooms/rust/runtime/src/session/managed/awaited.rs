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
/// so it reads the recorded answer once the receipt has left. Room
/// acquisition reads the result here first, and then `acquire_membership`
/// reads the receipt itself. Directory acquisition reads the receipt itself
/// through `acquire_registration`. Both can, because a result that retains
/// fields keeps its receipt until it is adopted and gets no recorded result.
/// Dropping this value ends the wait.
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

	/// Give up the command's receipt, as [`Command::release`] answers it: true
	/// once the receipt holds nothing for this sender, and false while its
	/// executor still runs. A receipt the session no longer holds, which
	/// includes one that left the replay window, answers released.
	pub(super) async fn release<D: Deadline + 'static>(&self) -> Result<bool, Error>
	where
		C: Borrow<Command<D>>,
	{
		Ok(match self.command.borrow().release().await? {
			workspace::Release::Released | workspace::Release::Kept => true,
			workspace::Release::Running => false,
		})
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
	use super::{Answer, Awaited, Sent};
	use rooms_glowcap::client::Error;
	use std::{cell::Cell, rc::Rc};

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

	/// A read uses an answer recorded before it without running the live read,
	/// uses one recorded while the live read was in flight once that read
	/// fails, and with none returns the live read's failure unchanged.
	#[tokio::test]
	async fn a_read_falls_back_to_an_answer_recorded_while_it_ran() {
		let awaited = Rc::new(Awaited::default());
		let answer = || Answer {
			status: "committed".into(),
			result: None,
		};
		let recorded = |answer: Answer| Some(Ok(answer.status));
		let refused = || Error::Observation("unknown effect".into());
		let sent = Sent::new((), awaited.wait("left"));
		let read = sent
			.read(recorded, async {
				awaited.record("left", answer());
				Err(refused())
			})
			.await;
		assert!(
			matches!(&read, Ok(status) if status.as_str() == Some("committed")),
			"the receipt left while the live read ran: {read:?}"
		);
		let unanswered = Sent::new((), awaited.wait("absent"));
		let read = unanswered.read(recorded, async { Err(refused()) }).await;
		assert!(
			matches!(&read, Err(Error::Observation(reason)) if reason == "unknown effect"),
			"no answer was recorded: {read:?}"
		);
		let polled = Cell::new(false);
		let read = sent
			.read(recorded, async {
				polled.set(true);
				Err(refused())
			})
			.await;
		assert!(read.is_ok() && !polled.get(), "the recorded answer comes first");
	}
}
