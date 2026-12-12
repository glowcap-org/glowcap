//! Admission and persistence for the bot’s shared provider session.
use super::{Asked, Cause, ConversationId, Env, Finish, Instant, Ran, Rooms, Run, TurnId, stopping, turn_link, watch};
use crate::bot::harness::{Act, Step};
use tokio::sync::MutexGuard;

pub(super) async fn acquire<'a, R: Rooms>(
	env: &'a Env<'_, R>,
	id: TurnId,
	(asked, stem): (&Asked, &str),
	ends: Instant,
	shutdown: &mut watch::Receiver<bool>,
) -> Result<MutexGuard<'a, ()>, Run> {
	check_admission(env, id, ends, shutdown)?;
	if let Ok(lease) = env.shared_agent.try_lock() {
		return Ok(lease);
	}

	let feed = env.feed(id);
	let mut called_off = feed.as_ref().map(|feed| feed.called_off());
	if let Some(feed) = &feed {
		feed.step(Step::of(Act::AgentAvailability { waiting: true }));
	}
	let wait = async {
		tokio::select! {
			biased;
			() = stopping(shutdown) => Err(Run::NotStarted),
			() = async {
				match &mut called_off {
					Some(called_off) => stopping(called_off).await,
					None => std::future::pending().await,
				}
			} => Err(Run::CalledOff),
			() = tokio::time::sleep_until(ends) => Err(queue_expired()),
			lease = env.shared_agent.lock() => Ok(lease),
		}
	};
	let lease = match &feed {
		Some(feed) => {
			let show = turn_link::queued(env, (id, &asked.conversation, asked.kind), stem, feed);
			let (lease, ()) = feed.pump(env.rooms, async { tokio::join!(wait, show) }).await;
			lease?
		}
		None => wait.await?,
	};
	check_admission(env, id, ends, shutdown)?;
	if let Some(feed) = &feed {
		feed.step(Step::of(Act::AgentAvailability { waiting: false }));
	}
	Ok(lease)
}

fn queue_expired() -> Run {
	Run::GiveUp(Cause::decided(
		None,
		"the agent was still busy when this turn's time ran out",
		None,
	))
}

fn check_admission<R: Rooms>(
	env: &Env<'_, R>,
	id: TurnId,
	ends: Instant,
	shutdown: &watch::Receiver<bool>,
) -> Result<(), Run> {
	if *shutdown.borrow() {
		Err(Run::NotStarted)
	} else if env.ledger.borrow().called_off(id) {
		Err(Run::CalledOff)
	} else if Instant::now() >= ends {
		Err(queue_expired())
	} else {
		Ok(())
	}
}

/// Check durable Stop again after asynchronous preparation, at the point
/// where the provider would first receive the turn.
pub(super) fn stopped_before_prompt<R: Rooms>(
	env: &Env<'_, R>,
	id: TurnId,
	ends: Instant,
	shutdown: &watch::Receiver<bool>,
) -> Option<Ran> {
	let finish = if *shutdown.borrow() {
		Finish::Cancelled
	} else if env.ledger.borrow().called_off(id) {
		Finish::CalledOff
	} else if Instant::now() >= ends {
		Finish::TimedOut
	} else {
		return None;
	};
	Some(Ran {
		finish,
		heard: super::Heard::NeverRan,
		session: None,
		notes: Vec::new(),
	})
}

/// Keep a new provider session while the turn holds the shared agent lease.
/// The final settlement still validates and keeps the session it used.
pub(super) fn keep_opened_shared<R: Rooms>(env: &Env<'_, R>, id: TurnId, session: &str) {
	if let Err(error) = env
		.harness_sessions
		.borrow_mut()
		.keep_shared(env.store, env.harness.name(), Some(session))
	{
		// tolerant: the final settlement can retry the session write.
		env.store.log(&format!(
			"turn {}: keeping the opened agent session failed: {error}",
			id.0
		));
	}
}

/// Remember the session a run reached, or forget one that was lost or that
/// only a fresh run got past, so it is never given to the harness again.
pub(super) fn keep_session<R: Rooms>(
	env: &Env<'_, R>,
	(id, stem): (TurnId, &str),
	tag: &str,
	conversation: &ConversationId,
	ran: &Ran,
	fresh: bool,
) {
	let name = env.harness.name();
	let lost = matches!(ran.finish, Finish::LostSession(_));
	let kept = match &ran.session {
		Some(session) if !lost && env.config.shared_session() => {
			env.harness_sessions
				.borrow_mut()
				.keep_shared(env.store, name, Some(session))
		}
		Some(session) if !lost => env.harness_sessions.borrow_mut().remember_scoped(
			env.store,
			name,
			conversation,
			session,
			env.ledger.borrow().scope(id),
		),
		_ if lost || fresh => {
			env.shown_threads.forget(stem);
			if env.config.shared_session() {
				env.harness_sessions.borrow_mut().keep_shared(env.store, name, None)
			} else {
				env.harness_sessions.borrow_mut().forget(env.store, name, conversation)
			}
		}
		_ => Ok(()),
	};
	if let Err(error) = kept {
		// tolerant: the turn's answer stands. The next message starts a new
		// harness session, or resumes a stale one the runner then refuses.
		env.store
			.log(&format!("{tag}: keeping the harness session failed: {error}"));
	}
}
