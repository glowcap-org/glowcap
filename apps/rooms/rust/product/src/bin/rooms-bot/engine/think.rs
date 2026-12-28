//! The thinking stage of a turn: run the harness until it answers, or until
//! the turn has spent its runs, and fix the reply's lines in the ledger. Each
//! step writes the ledger before it acts and reads it to decide what comes
//! next, so a bot restarted at any point resumes here.
//!
//! The harness's effects are not undone by a failed write, so a run's result
//! is held in memory until the ledger takes it. A failed write of the reply is
//! retried with backoff and never runs the harness again while this process
//! lives. A bot that dies before that write lands reruns the turn after a
//! restart, because nothing durable says the harness already answered. A turn
//! the agent cannot answer is recorded once, for the room and the operator,
//! as a [`Cause`].
mod cause;
mod invocation;
#[cfg(all(test, feature = "test-support"))]
mod recovery_tests;
#[cfg(test)]
#[cfg(feature = "test-support")]
mod start_tests;
use super::{Backoff, Env, Step, failure_part, feed, report_failure, stopping, waited};
use crate::bot::words::SAVE_RETRIED_WITHOUT_RUNNING;
use crate::bot::{
	act, actions, config, context,
	error::Error,
	fault::{self, Fail},
	harness::{FailureKind, Turn},
	home, inbox,
	ledger::{Asked, Content, Ledger, MAX_RUNS, Part, Phase, Progress, Runs, TurnId},
	opens, prompt, reply,
	rooms::{ConversationId, Rooms},
	runner::{Deadline, Finish, Heard, Place, Ran, Told, Whose},
	status::Activity,
	store, words,
};
use cause::Cause;
use rooms_platform::storage::StorageError;
use std::time::Duration;
use tokio::{sync::watch, time::Instant};

/// What one run of the harness amounts to for the ledger.
enum Run {
	Answer(String),
	/// The run failed in a way another run may fix.
	Retry(FailureKind),
	/// Another run cannot help.
	GiveUp(Cause),
	/// A reader called the turn off, so it ends with no answer and no other
	/// run.
	CalledOff,
	/// The bot's stop ended a run that had started, so the ledger records it
	/// cut off.
	Stopped,
	/// The bot's stop came before the run started, so the ledger is as it was:
	/// no run is cut off, and one a crash left in flight stays counted.
	NotStarted,
}

impl Run {
	/// This result for a turn whose reader's stop is saved. The feed takes a
	/// stop until the turn's ending is known, and it can still be finishing
	/// a call after the run returns. The stop then owns the ending, so what
	/// the run brought back is dropped, as the stopped record already shows.
	/// A run the bot's own stop ended is still recorded cut off.
	fn under_stop(self, called_off: bool) -> Self {
		match self {
			Self::Answer(_) | Self::Retry(_) | Self::GiveUp(_) if called_off => Self::CalledOff,
			run => run,
		}
	}
}

/// What the runs of one reply share while this process serves it: the
/// deadline the agent's work moves for them all, and the kind of the last
/// run that ended in a retry, for the give-up after the last try. [`run`]
/// keeps it while a failure that may clear sends the turn back to think, and
/// drops it once the turn stops thinking, so a restart or a halt starts both
/// afresh.
#[derive(Clone)]
pub struct Reply {
	deadline: Deadline,
	last_kind: Option<FailureKind>,
}

/// A reply whose ledger write has not landed. [`fix_reply`] keeps it while
/// a write may succeed on retry, including across a halt. A permanent write
/// failure replaces the answer with a failure line.
#[derive(Clone)]
pub struct Unsaved {
	content: Content,
	parts: Vec<Part>,
	/// The give-up this reply ends the turn with, recorded once the reply is
	/// saved, however many starts and halts that takes.
	cause: Option<Cause>,
}

/// Think until the turn's reply is fixed. The action budget closes then
/// (`close_budget`), so no verb acts for the turn once its agent has stopped.
/// A stopped turn keeps its budget for the run that resumes it.
pub async fn run<R: Rooms>(env: &Env<'_, R>, id: TurnId, stop: &mut watch::Receiver<bool>) -> Result<Step, Error> {
	let step = match think(env, id, stop).await {
		Ok(step) => step,
		// A failure that waiting will not clear ends the turn with a failure
		// line, and the line's own write is retried like any reply.
		Err(error) if !error.is_transient() && matches!(env.ledger.borrow().phase(id), Some(Phase::Running { .. })) => {
			report_failure(env, id, Activity::Thinking, &error);
			env.replies.borrow_mut().remove(&id);
			fail_turn(env, id, "something went wrong on my side", None, stop).await?
		}
		Err(error) => return Err(error),
	};
	env.replies.borrow_mut().remove(&id);
	Ok(step)
}

async fn think<R: Rooms>(env: &Env<'_, R>, id: TurnId, stop: &mut watch::Receiver<bool>) -> Result<Step, Error> {
	// `--deadline` is how long one reply may show no work, so every run of
	// this turn shares it, across a think a failure sent back here too.
	// A turn the bot restarted between tries has no memory of its last kind, so
	// the note its ledger row keeps for that run names it.
	let stored = match env.ledger.borrow().phase(id) {
		Some(Phase::Running { note: Some(note), .. }) => FailureKind::of_label(note),
		_ => None,
	};
	let Reply {
		deadline,
		mut last_kind,
	} = env
		.replies
		.borrow_mut()
		.entry(id)
		.or_insert_with(|| Reply {
			deadline: Deadline::starting(Duration::from_secs(env.config.deadline_secs)),
			last_kind: stored,
		})
		.clone();
	let mut unsaved = env.unsaved.borrow_mut().remove(&id);
	loop {
		let phase = env.ledger.borrow().phase(id).cloned();
		let (asked, stored_spent, note, progress, called_off) = match phase {
			Some(Phase::Running {
				asked,
				runs: Runs { spent, progress },
				note,
				called_off,
			}) => (asked, spent, note, progress, called_off),
			Some(Phase::Sending { .. }) => return Ok(Step::Deliver),
			Some(Phase::Done { .. }) => return Ok(Step::Finished),
			None => return Err(Ledger::invariant("a turn left the ledger while it ran")),
		};
		if let Some(Unsaved { content, parts, cause }) = unsaved.take() {
			return fix_reply(env, id, (content, parts, cause), stop).await;
		}
		if called_off {
			// The saved stop owes every command the turn started an ask to
			// stop, which the reader's call may have failed to make. A
			// transient error tries this step again, and any other fails the
			// turn as it would anywhere in the step.
			crate::bot::background::stop_turn(env.store.root(), id, crate::bot::reminders::now())?;
			let parts = answer_parts(env, id, reply::NO_REPLY)?;
			return fix_reply(env, id, (Content::Answer, parts, None), stop).await;
		}
		if env.ledger.borrow().reply_route(id).is_some() {
			// A resumed thinking stage cannot restore the original live
			// question. Its saved replacement route still owns the reply.
			return continued_interrupted(env, id, stop).await;
		}
		// A run still in flight at startup ended with the bot that ran it, and
		// it counts, since the harness may be what ended the bot.
		let spent = match progress {
			Progress::InFlight => stored_spent.saturating_add(1),
			Progress::Ready | Progress::CutOff => stored_spent,
		};
		if !super::private::prepare(env, id, &asked)? {
			return feed::end_running(env, id, "its original direct inbox is unavailable", stop).await;
		}
		if let Some(step) = super::checkins::before_thinking(env, id, stop).await? {
			return Ok(step);
		}
		context::remember(env.store, &asked.conversation, &asked.triggers);
		if env.ledger.borrow().scheduled(id).is_some() && (progress != Progress::Ready || stored_spent > 0) {
			let cause = Cause::decided(
				None,
				"the scheduled check-in was interrupted before its answer was saved. It was not run again",
				None,
			);
			return fail_turn(env, id, &cause.room.clone(), Some(cause), stop).await;
		}
		if spent >= MAX_RUNS {
			let reason = note.as_deref().unwrap_or("the work was cut off");
			let said = format!("{reason}, after {spent} tries");
			let cause = Cause::decided(last_kind, &said, None);
			return fail_turn(env, id, &cause.room.clone(), Some(cause), stop).await;
		}
		let before = Runs {
			spent: stored_spent,
			progress,
		};
		feed::open(env, id, &asked, deadline.ends(), stop).await;
		// A turn with no transcript takes no reader's stop.
		match env.feed(id) {
			Some(feed) => feed.bound_by(&deadline),
			None => deadline.hold(),
		}
		let run = if env.ledger.borrow().called_off(id) {
			Run::CalledOff
		} else {
			let attempt = invocation::attempt(env, id, &asked, (spent, before), &deadline, stop);
			// The attempt releases its provider lease before the feed waits
			// for its final in-flight publication.
			match env.feed(id) {
				Some(feed) => feed.pump(env.rooms, attempt).await?,
				None => attempt.await?,
			}
		};
		let called_off = env.ledger.borrow().called_off(id);
		match run.under_stop(called_off) {
			Run::Answer(text) => {
				env.facts.borrow_mut().answered();
				let parts = answer_parts(env, id, &text)?;
				return fix_reply(env, id, (Content::Answer, parts, None), stop).await;
			}
			Run::Retry(kind) if env.ledger.borrow().scheduled(id).is_some() => {
				let cause = Cause::failed(kind);
				return fail_turn(env, id, &cause.room.clone(), Some(cause), stop).await;
			}
			Run::Retry(_) if env.ledger.borrow().reply_route(id).is_some() => {
				return continued_interrupted(env, id, stop).await;
			}
			Run::Retry(kind) => {
				if let Some(feed) = env.feed(id) {
					feed.retrying(kind.label());
				}
				last_kind = Some(kind);
				env.replies.borrow_mut().insert(
					id,
					Reply {
						deadline: deadline.clone(),
						last_kind,
					},
				);
				if fault::fails(Fail::RetryWrite) {
					return Err(Error::Storage(StorageError::Io(std::io::Error::from_raw_os_error(5))));
				}
				env.ledger.borrow_mut().retry(env.store, id, kind.label().to_owned())?;
			}
			Run::GiveUp(cause) => {
				return fail_turn(env, id, &cause.room.clone(), Some(cause), stop).await;
			}
			Run::CalledOff if env.feed(id).is_some_and(|feed| feed.direct_authority_lost()) => {
				return feed::end_running(env, id, "its replacement direct route could not be recorded", stop).await;
			}
			// The ledger holds the stop, so the loop's top answers it.
			Run::CalledOff => continue,
			Run::NotStarted => return Ok(Step::Stopped),
			Run::Stopped => {
				// The bot's own stop is not a failed run, so it spends none,
				// and memory keeps that when the write fails.
				let mut ledger = env.ledger.borrow_mut();
				ledger.cut_off(id)?;
				if fault::fails(Fail::CutOffWrite) {
					return Err(Error::Storage(StorageError::Io(std::io::Error::from_raw_os_error(5))));
				}
				ledger.durable(env.store)?;
				return Ok(Step::Stopped);
			}
		}
	}
}

async fn continued_interrupted<R: Rooms>(
	env: &Env<'_, R>,
	id: TurnId,
	stop: &mut watch::Receiver<bool>,
) -> Result<Step, Error> {
	let reason = "the continued turn was interrupted. Send your request again here";
	let cause = Cause::decided(None, reason, None);
	fail_turn(env, id, reason, Some(cause), stop).await
}

/// The lines an agent's answer becomes, none when it ends with the no-reply
/// mark.
fn answer_parts<R: Rooms>(env: &Env<'_, R>, id: TurnId, text: &str) -> Result<Vec<Part>, Error> {
	if reply::before_no_reply(text).is_some() {
		return Ok(Vec::new());
	}
	let parts = reply::split(text, env.ledger.borrow().scheduled(id).is_some());
	if parts.len() == reply::MAX_PARTS && parts.last().is_some_and(|last| last.ends_with(words::CUT_NOTICE)) {
		env.store.log(&format!(
			"turn {}: the answer ran past {} lines and was cut",
			id.0,
			reply::MAX_PARTS
		));
	}
	let key = crate::bot::identity::action_key(env.store.root())?;
	parts
		.into_iter()
		.map(|text| {
			Ok(Part {
				operation: key.mint()?,
				text,
			})
		})
		.collect()
}

/// End the turn with a failure line that says `reason`. This is the one place
/// a turn's failure line is built, and its write is retried like any reply.
async fn fail_turn<R: Rooms>(
	env: &Env<'_, R>,
	id: TurnId,
	reason: &str,
	cause: Option<Cause>,
	stop: &mut watch::Receiver<bool>,
) -> Result<Step, Error> {
	let part = failure_part(env, id, reason)?;
	fix_reply(env, id, (Content::Failure, vec![part], cause), stop).await
}

/// Close the action budget of turn `id` before its reply is written, so no
/// verb can begin an action between the budget and the ledger's `Sending`
/// row, where the serving loop starts settling the turn's actions. A budget
/// that stays open lets a process the agent detached begin one more action,
/// which the loop settles like any other.
fn close_budget<R: Rooms>(env: &Env<'_, R>, id: TurnId) {
	let conversation = match env.ledger.borrow().phase(id) {
		Some(Phase::Running { asked, .. }) => asked.conversation.clone(),
		_ => return,
	};
	if let Err(error) = actions::close(env.store.root(), &conversation) {
		// tolerant: the reply must still go out. A verb that slips through an
		// open budget leaves a claim the loop removes and settles from the
		// operation alone, and the loop's keep or release and the verb's are
		// both idempotent: the session answers kept for an adopted receipt and
		// released for a released one, and a claim removed twice is no error.
		// The budget stays bounded, and the conversation's next turn closes it.
		env.store.log(&format!("turn {}: {error}", id.0));
	}
}

/// Fix a reply the harness already produced in the ledger. A write that can
/// clear with time is retried after a wait and never sends the turn back to
/// the harness. A stop leaves the reply unwritten, and a failure that waiting
/// cannot clear is the caller's. Until the write lands the reply stays
/// [`Unsaved`], so the turn's next think writes it again.
async fn fix_reply<R: Rooms>(
	env: &Env<'_, R>,
	id: TurnId,
	(content, parts, cause): (Content, Vec<Part>, Option<Cause>),
	stop: &mut watch::Receiver<bool>,
) -> Result<Step, Error> {
	env.unsaved.borrow_mut().insert(
		id,
		Unsaved {
			content,
			parts: parts.clone(),
			cause: cause.clone(),
		},
	);
	close_budget(env, id);
	if let Some(feed) = env.feed(id) {
		match (content, parts.first()) {
			(Content::Failure, Some(part)) => feed.failed(&part.text),
			(Content::Answer, None) => feed.declined(),
			_ => feed.answered(),
		}
	}
	let mut backoff = Backoff::standard();
	let mut failed = false;
	loop {
		let written = if fault::fails(Fail::AnswerWrite) {
			Err(Error::Storage(StorageError::Io(std::io::Error::from_raw_os_error(5))))
		} else if fault::fails(Fail::AnswerRefused) {
			Err(Error::Storage(StorageError::Io(std::io::Error::from_raw_os_error(13))))
		} else {
			env.ledger.borrow_mut().answer(env.store, id, content, parts.clone())
		};
		match written {
			Ok(()) => {
				env.unsaved.borrow_mut().remove(&id);
				if failed {
					env.facts.borrow_mut().recovered(Activity::Saving);
				}
				// Once the reply is saved, so a save that fails does not count
				// the give-up a second time when the turn runs again.
				if let Some(cause) = &cause {
					cause.record(env, id);
				}
				return Ok(Step::Deliver);
			}
			Err(error) if error.is_transient() => {
				failed = true;
				env.store.log(&format!(
					"turn {}: saving the harness's answer failed, {SAVE_RETRIED_WITHOUT_RUNNING}: {error}",
					id.0
				));
				env.facts.borrow_mut().failed(Activity::Saving, &error);
				env.publish();
				if !waited(backoff.next(), stop).await {
					return Ok(Step::Stopped);
				}
			}
			Err(error) => return Err(error),
		}
	}
}

/// What a finished run means for the turn.
/// `cut_short` is whether the agent still worked when a deadline held
/// because no reader could stop the turn passed.
fn run_of<R: Rooms>(env: &Env<'_, R>, tag: &str, finish: Finish, cut_short: bool) -> Run {
	match finish {
		Finish::Cancelled => Run::Stopped,
		Finish::CalledOff => Run::CalledOff,
		Finish::TimedOut if cut_short => {
			let secs = env.config.deadline_secs;
			env.store.log(&format!(
				"{tag}: no reader could stop it, and it did not finish in {secs} seconds"
			));
			let said = format!("no one could stop the agent, and it did not finish in {secs} seconds");
			Run::GiveUp(Cause::decided(
				None,
				&said,
				Some("Raise --deadline if the work needs longer"),
			))
		}
		Finish::TimedOut => {
			env.store.log(&format!(
				"{tag}: showed no work for {} seconds",
				env.config.deadline_secs
			));
			let said = format!("the agent showed no work for {} seconds", env.config.deadline_secs);
			Run::GiveUp(Cause::decided(
				None,
				&said,
				Some("Raise --deadline if one step of the work needs longer"),
			))
		}
		Finish::ResumeMissing(detail) if env.config.shared_session() => {
			env.store.log(&format!("{tag}: {detail}"));
			Run::GiveUp(Cause::decided(
				None,
				"the shared agent lost its session history. Send the details it needs again, or include your task handle if you saved one",
				None,
			))
		}
		Finish::LostSession(detail) if env.config.shared_session() => {
			env.store.log(&format!("{tag}: {detail}"));
			Run::GiveUp(Cause::decided(
				None,
				"the adapter did not confirm the saved shared agent session. Ask the bot operator to check it before sending your message again",
				Some("Check bot.log for the adapter's session response"),
			))
		}
		Finish::LostSession(detail) | Finish::ResumeMissing(detail) => {
			env.store.log(&format!("{tag}: {detail}"));
			Run::GiveUp(Cause::decided(
				None,
				"the agent lost this conversation's history, so the next message starts a new one",
				None,
			))
		}
		Finish::SessionNotSaved(detail) => {
			let file = crate::bot::harness_sessions::SHARED_FILE;
			env.store.log(&format!("{tag}: could not keep {file}: {detail}"));
			Run::GiveUp(Cause::decided(
				None,
				"the bot could not save the shared agent session",
				Some(&format!(
					"Check bot.log for the {file} failure. Send a new message after resolving it"
				)),
			))
		}
		Finish::RequestsUnavailable => Run::GiveUp(Cause::decided(
			None,
			"the turn ended because Rooms could no longer take an answer to the agent's request. Send your message again to continue",
			Some("Check bot.log for the transcript failure"),
		)),
		Finish::Failed(kind, detail) => {
			env.store.log(&format!("{tag}: {}", kind.logged(&detail)));
			if kind.retryable() {
				Run::Retry(kind)
			} else {
				Run::GiveUp(Cause::failed(kind))
			}
		}
		Finish::Answered(text) if text.trim().is_empty() => {
			env.store.log(&format!("{tag}: the harness answered with nothing"));
			Run::Retry(FailureKind::Crash)
		}
		Finish::Answered(text) => Run::Answer(text.trim_end().to_owned()),
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	/// A reader's stop taken after the run returned still ends the turn as
	/// stopped: the answer, the retry and the give-up are dropped. The bot's
	/// own stop keeps its record of a cut-off run.
	#[test]
	fn a_saved_stop_ends_the_turn_whatever_its_run_brought_back() {
		let give_up = || Run::GiveUp(Cause::failed(FailureKind::SignIn));
		for run in [Run::Answer("done".into()), Run::Retry(FailureKind::Crash), give_up()] {
			assert!(matches!(run.under_stop(true), Run::CalledOff));
		}
		assert!(matches!(Run::Answer("done".into()).under_stop(false), Run::Answer(text) if text == "done"));
		assert!(matches!(
			Run::Retry(FailureKind::Crash).under_stop(false),
			Run::Retry(FailureKind::Crash)
		));
		assert!(matches!(give_up().under_stop(false), Run::GiveUp(_)));
		assert!(matches!(Run::Stopped.under_stop(true), Run::Stopped));
		assert!(matches!(Run::NotStarted.under_stop(true), Run::NotStarted));
	}

	#[test]
	fn a_sign_in_give_up_holds_fixed_words_and_the_next_step_for_the_room_and_the_operator() {
		let cause = Cause::failed(FailureKind::SignIn);
		assert_eq!(cause.room, "the agent refused its sign-in");
		assert_eq!(
			cause.operator,
			"the agent refused its sign-in. Sign the agent in again, as the user that runs it"
		);
	}

	#[test]
	fn a_give_up_the_bot_decided_names_a_step_only_when_one_is_the_operators() {
		let lost = Cause::decided(None, "the agent lost the history", None);
		assert_eq!(lost.operator, lost.room);
		let late = Cause::decided(None, "too slow", Some("Raise --deadline"));
		assert_eq!(late.operator, "too slow. Raise --deadline");
		let crashed = Cause::decided(Some(FailureKind::Crash), "stopped, after 2 tries", None);
		assert!(crashed.operator.starts_with("stopped, after 2 tries. "));
	}
}
