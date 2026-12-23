//! The time a verb may spend: one [`Budget`] from its own start, the steps
//! that draw from it, and the [`Curtail`] a client uses to stop a tool call's
//! wait early.
use super::fault;
use std::{future::Future, time::Duration};
use tokio::{
	sync::watch,
	time::{Instant, sleep_until},
};

/// How long a verb runs at most, from its own start: connecting, opening a
/// `--dm`, sending, waiting, and keeping all draw from this one budget, and a
/// verb that spends it prints what it knows and exits. It is below
/// [`CLAUDE_BASH_DEFAULT_MS`], so a verb that keeps its budget prints before
/// that harness ends it.
pub const VERB_BUDGET_MS: u64 = 100_000;
/// What a verb leaves of its budget for its last look at the session and its
/// printed answer: every step before the look stops this long before the end.
pub const SETTLE_TAIL_MS: u64 = 10_000;
/// What a verb leaves of the turn after its budget, for the agent to read the
/// answer and finish its reply.
pub const SEND_RESERVE_MS: u64 = 30_000;
/// The default foreground tool timeout the bot sets on every Claude run.
pub const CLAUDE_BASH_DEFAULT_MS: u64 = 120_000;

const _: () = assert!(SETTLE_TAIL_MS < VERB_BUDGET_MS);
const _: () = assert!(VERB_BUDGET_MS < CLAUDE_BASH_DEFAULT_MS);

/// A step of a verb that draws from its [`Budget`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Step {
	/// Dialing the session and attaching.
	Attach,
	/// Reaching the conversation `--dm` names.
	Open,
	/// The call to the session: preparing, sending, waiting, and keeping.
	Call,
	/// The one look at the session that settles an action the call left open.
	Look,
}

impl Step {
	/// Whether a test armed this step's budget as spent.
	fn spent(self) -> bool {
		use fault::Fail;
		fault::fails(match self {
			Self::Attach => Fail::SpentAttach,
			Self::Open => Fail::SpentOpen,
			Self::Call => Fail::SpentCall,
			Self::Look => Fail::SpentLook,
		})
	}
}

/// The sender that curtails one verb's wait from outside it: its client no
/// longer wants the answer, so the verb stops every step before its closing
/// look and answers what it found.
pub struct Curtail(watch::Sender<Option<Instant>>);

/// The receiver of a [`Curtail`], held by the [`Budget`] of the verb it
/// curtails.
#[derive(Clone, Debug)]
pub struct Curtailed(watch::Receiver<Option<Instant>>);

/// A [`Curtail`] and the [`Curtailed`] it sets.
pub fn curtailing() -> (Curtail, Curtailed) {
	let (send, receive) = watch::channel(None);
	(Curtail(send), Curtailed(receive))
}

impl Curtail {
	/// Curtail the wait now. The first call records the time and later calls
	/// change nothing.
	pub fn now(&self) {
		self.0.send_if_modified(|at| {
			let first = at.is_none();
			if first {
				*at = Some(Instant::now());
			}
			first
		});
	}
}

impl Curtailed {
	/// When the wait was curtailed, if it has been.
	pub fn at(&self) -> Option<Instant> {
		*self.0.borrow()
	}

	/// Wait until the wait is curtailed, and say when. A wait whose sender is
	/// gone is never curtailed.
	pub async fn when(&self) -> Instant {
		let mut watching = self.0.clone();
		let at = watching.wait_for(Option::is_some).await.ok().and_then(|at| *at);
		match at {
			Some(at) => at,
			None => std::future::pending().await,
		}
	}
}

/// When the closing look stops: the end of the budget, or the settle tail
/// after the wait was curtailed when that comes first.
pub(super) fn look_end(end: Instant, curtailed: Option<Instant>) -> Instant {
	curtailed.map_or(end, |at| end.min(at + Duration::from_millis(SETTLE_TAIL_MS)))
}

/// The one deadline of a verb. Every step but the look stops
/// [`SETTLE_TAIL_MS`] before it, and the look and the close stop at it. A
/// budget that is curtailed stops those steps at once, and its look stops
/// [`SETTLE_TAIL_MS`] after the curtail when that is sooner.
#[derive(Clone, Debug)]
pub struct Budget {
	/// When the steps before the look stop.
	pub(super) main_end: Instant,
	/// When the verb is spent.
	end: Instant,
	/// What the budget held at the start, in milliseconds.
	held_ms: u64,
	/// The wait's curtailing, for a verb a client can stop waiting for.
	curtailed: Option<Curtailed>,
}

impl Budget {
	/// The budget of a verb that starts now in a turn that ends at `ends`:
	/// [`VERB_BUDGET_MS`], and what the turn has left less
	/// [`SEND_RESERVE_MS`] when that is less.
	pub(super) fn starting(ends: Option<std::time::SystemTime>) -> Self {
		let held_ms = match ends {
			None => VERB_BUDGET_MS,
			Some(ends) => ends
				.duration_since(std::time::SystemTime::now())
				.map_or(0, |left| left.as_millis() as u64)
				.saturating_sub(SEND_RESERVE_MS)
				.min(VERB_BUDGET_MS),
		};
		let end = Instant::now() + Duration::from_millis(held_ms);
		let main_end = end.checked_sub(Duration::from_millis(SETTLE_TAIL_MS)).unwrap_or(end);
		Self {
			main_end,
			end,
			held_ms,
			curtailed: None,
		}
	}

	/// This budget, curtailed by `curtailed`.
	pub(super) fn curtailed_by(self, curtailed: Curtailed) -> Self {
		Self {
			curtailed: Some(curtailed),
			..self
		}
	}

	/// Whether the budget held room for the tail and a step before it.
	pub fn roomy(&self) -> bool {
		self.held_ms > SETTLE_TAIL_MS
	}

	/// Whether the client stopped waiting for the verb's answer.
	pub fn is_curtailed(&self) -> bool {
		self.curtailed
			.as_ref()
			.is_some_and(|curtailed| curtailed.at().is_some())
	}

	/// Wait until the steps before the look must stop: their share of the
	/// budget ends, or the budget is curtailed. A step that has to clean up
	/// takes this as its stop, where [`Budget::within`] drops it.
	pub async fn main_ends(&self) {
		let Some(curtailed) = &self.curtailed else {
			return sleep_until(self.main_end).await;
		};
		tokio::select! {
			() = sleep_until(self.main_end) => {}
			_ = curtailed.when() => {}
		}
	}

	/// What the steps before the look have left, in milliseconds. A curtailed
	/// budget has none.
	pub fn main_ms(&self) -> u64 {
		if self.is_curtailed() {
			return 0;
		}
		self.main_end.saturating_duration_since(Instant::now()).as_millis() as u64
	}

	/// Run `work` as `step`, or none when the budget ends first. A step before
	/// the look also ends when the budget is curtailed, even before it starts.
	/// A test can arm a step as spent, and then `work` is never polled.
	pub async fn within<T>(&self, step: Step, work: impl Future<Output = T>) -> Option<T> {
		if step.spent() {
			return None;
		}
		if step == Step::Look {
			return self.until_look_ends(work).await;
		}
		if self.is_curtailed() {
			return None;
		}
		tokio::select! {
			biased;
			done = work => Some(done),
			() = self.main_ends() => None,
		}
	}

	/// Run `work` until the budget is spent, with no step to arm. A curtailed
	/// budget is spent when its look ends.
	pub async fn until_spent<T>(&self, work: impl Future<Output = T>) -> Option<T> {
		self.until_look_ends(work).await
	}

	async fn until_look_ends<T>(&self, work: impl Future<Output = T>) -> Option<T> {
		let ends = async {
			let Some(curtailed) = &self.curtailed else {
				return sleep_until(self.end).await;
			};
			tokio::select! {
				biased;
				() = sleep_until(self.end) => {}
				at = curtailed.when() => sleep_until(look_end(self.end, Some(at))).await,
			}
		};
		tokio::select! {
			biased;
			done = work => Some(done),
			() = ends => None,
		}
	}
}
