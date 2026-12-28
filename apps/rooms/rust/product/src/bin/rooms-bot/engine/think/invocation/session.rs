//! Admission and persistence for the bot’s shared provider session.
use super::{
	Cause, ConversationId, Deadline, Env, Finish, Inputs, Instant, Ran, Rooms, Run, Told, TurnId,
	shown_threads::Origin, stopping, turn_link, watch,
};
use crate::bot::{
	engine::feed::Feed,
	harness::{Act, Step},
	ledger::AgentLine,
	runner::thread,
};
use tokio::sync::MutexGuard;

/// Take the shared agent, waiting behind the turn that holds it. The wait
/// has no clock of its own: the holder ends by its own deadline or a
/// reader's stop, and a reader can stop a queued turn that shows a
/// transcript. The reply's wait for work starts once the agent is free.
pub(super) async fn acquire<'a, R: Rooms>(
	env: &'a Env<'_, R>,
	id: TurnId,
	(origin, stem): (&Origin, &str),
	deadline: &Deadline,
	shutdown: &mut watch::Receiver<bool>,
) -> Result<MutexGuard<'a, ()>, Run> {
	check_admission(env, id, deadline.ends(), shutdown)?;
	if let Ok(lease) = env.shared_agent.try_lock() {
		return Ok(lease);
	}

	let feed = env.feed(id);
	let mut called_off = feed.as_ref().map(|feed| feed.called_off());
	if let Some(feed) = &feed {
		feed.step(Step::of(Act::AgentAvailability { waiting: true }));
		turn_link::queued(env, id, origin, stem, feed);
	}
	let lease = tokio::select! {
		biased;
		() = stopping(shutdown) => Err(Run::NotStarted),
		() = stopping_turn(&mut called_off) => Err(Run::CalledOff),
		lease = env.shared_agent.lock() => Ok(lease),
	}?;
	deadline.freed();
	check_admission(env, id, deadline.ends(), shutdown)?;
	if let Some(feed) = &feed {
		feed.step(Step::of(Act::AgentAvailability { waiting: false }));
	}
	Ok(lease)
}

pub(super) async fn stopping_turn(called_off: &mut Option<watch::Receiver<bool>>) {
	match called_off {
		Some(called_off) => stopping(called_off).await,
		None => std::future::pending().await,
	}
}

fn admission_expired() -> Run {
	Run::GiveUp(Cause::decided(
		None,
		"the turn ran out of time before it could start. Send your message again",
		None,
	))
}

/// A shared turn can expire while its room-facing setup is still running.
pub(super) fn before_inbox<R: Rooms>(
	env: &Env<'_, R>,
	id: TurnId,
	ends: Instant,
	shutdown: &watch::Receiver<bool>,
) -> Result<(), Run> {
	if env.config.shared_session() {
		check_admission(env, id, ends, shutdown)?;
	}
	Ok(())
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
		Err(admission_expired())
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

/// Only published routes can take an answer for a shared turn whose agent
/// line still owes delivery. The provider can run with no such route, but
/// it cannot wait for an answer nobody can yet give.
pub(super) fn ready_answers<'a, R: Rooms>(
	env: &'a Env<'_, R>,
	inputs: &'a Inputs<'_>,
	feed: &'a Feed,
	told: Told<'a>,
) -> Told<'a> {
	let (mut answering, replied) = feed.answers();
	let member_route = !inputs.shared
		|| matches!(
			env.ledger.borrow().agent_line(inputs.id),
			Some(AgentLine::Posted { .. })
		);
	answering.questions &= member_route;
	let direct = if answering.questions {
		feed.direct_run(|turn, scope| env.ledger.borrow_mut().bind_reply_route(env.store, turn, scope))
	} else {
		None
	};
	let told = told
		.answered(replied, answering, thread::REQUEST_WAIT)
		.continuing(direct)
		.listing(feed.operator_listing(), member_route);
	match feed.room_asker() {
		Some(author) if answering.questions => {
			let conversation = inputs.conversation;
			told.observing(move || env.rooms.asker_presence(conversation, author))
		}
		_ => told,
	}
}

/// Keep a new provider session while the turn holds the shared agent lease.
pub(super) fn keep_opened_shared<R: Rooms>(env: &Env<'_, R>, session: &str) -> Result<(), crate::bot::error::Error> {
	env.harness_sessions
		.borrow_mut()
		.keep_shared(env.store, env.harness.name(), Some(session))
}

/// Remember the session a run reached, or forget one that was lost or that
/// only a fresh run got past, so it is never given to the harness again.
pub(super) fn keep_session<R: Rooms>(
	env: &Env<'_, R>,
	(id, stem): (TurnId, &str),
	tag: &str,
	conversation: &ConversationId,
	ran: &mut Ran,
	(attempted, fresh): (Option<&str>, bool),
) {
	let name = env.harness.name();
	let shared = env.config.shared_session();
	if shared && matches!(ran.finish, Finish::LostSession(_)) {
		return;
	}
	if shared && matches!(ran.finish, Finish::ResumeMissing(_)) {
		if let Err(error) = env.clear_missing_shared_session() {
			ran.finish = Finish::SessionNotSaved(format!("could not clear the missing shared session: {error}"));
		}
		return;
	}
	let lost = matches!(ran.finish, Finish::LostSession(_));
	let kept = match &ran.session {
		Some(session) if shared => {
			let mut sessions = env.harness_sessions.borrow_mut();
			// Stop and deadline can settle before the runner classifies a
			// mismatch. The ID accepted at startup also owns a fresh run.
			if attempted
				.or_else(|| sessions.shared(name))
				.is_some_and(|accepted| accepted != session.as_str())
			{
				env.store
					.log(&format!("{tag}: the provider reported a different shared session ID"));
				return;
			}
			sessions.keep_shared(env.store, name, Some(session))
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
			env.harness_sessions.borrow_mut().forget(env.store, name, conversation)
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

#[cfg(all(test, feature = "test-support"))]
#[tokio::test(start_paused = true)]
async fn a_turn_that_expired_before_admission_does_not_blame_the_agent() {
	let parts = crate::bot::engine::fixture::parts("bot-expired-before-admission");
	let env = parts.env();
	let (_stop, shutdown) = watch::channel(false);
	let ends = Instant::now();
	let Err(Run::GiveUp(cause)) = check_admission(&env, TurnId(1), ends, &shutdown) else {
		panic!("an expired turn was admitted")
	};
	assert!(cause.room.contains("before it could start"), "{}", cause.room);
}

#[cfg(all(test, feature = "test-support"))]
#[test]
fn a_terminal_stop_cannot_replace_the_accepted_shared_session() {
	let mut parts = crate::bot::engine::fixture::parts("bot-mismatched-session-on-stop");
	parts.config.session_scope = crate::bot::config::SessionScope::Bot;
	let env = parts.env();
	let conversation = ConversationId::new("room");
	let settle = |finish, session: Option<&str>, attempted| {
		let mut ran = Ran {
			finish,
			heard: super::Heard::Engaged,
			session: session.map(str::to_owned),
			notes: Vec::new(),
		};
		keep_session(
			&env,
			(TurnId(1), "room"),
			"turn 1",
			&conversation,
			&mut ran,
			(attempted, false),
		);
	};

	settle(Finish::CalledOff, Some("saved"), None);
	for finish in [Finish::CalledOff, Finish::Cancelled, Finish::TimedOut] {
		settle(finish, Some("different"), Some("saved"));
	}
	settle(Finish::TimedOut, Some("different"), None);
	let reread = || {
		crate::bot::harness_sessions::HarnessSessions::load(env.store)
			.unwrap()
			.load_shared(env.store, None)
			.unwrap()
	};
	assert_eq!(reread().shared(env.harness.name()), Some("saved"));

	settle(Finish::ResumeMissing("missing".into()), None, Some("saved"));
	assert_eq!(reread().shared(env.harness.name()), None);
}

#[cfg(all(test, feature = "test-support"))]
#[test]
fn the_shared_session_reset_waits_for_a_writable_state_path() {
	use crate::bot::harness_sessions::{HarnessSessions, SHARED_FILE};
	use std::fs;

	let mut parts = crate::bot::engine::fixture::parts("bot-shared-reset-write-failure");
	parts.config.session_scope = crate::bot::config::SessionScope::Bot;
	let env = parts.env();
	let name = env.harness.name();
	keep_opened_shared(&env, "saved").unwrap();
	let path = env.store.root().join(SHARED_FILE);
	let saved = env.store.root().join("shared-session.saved");
	fs::rename(&path, &saved).unwrap();
	fs::create_dir(&path).unwrap();

	let reset = || {
		let mut ran = Ran {
			finish: Finish::ResumeMissing("missing".into()),
			heard: super::Heard::Silent,
			session: None,
			notes: Vec::new(),
		};
		keep_session(
			&env,
			(TurnId(1), "room"),
			"turn 1",
			&ConversationId::new("room"),
			&mut ran,
			(Some("saved"), false),
		);
		ran.finish
	};
	assert!(matches!(reset(), Finish::SessionNotSaved(_)));
	assert_eq!(env.harness_sessions.borrow().shared(name), Some("saved"));

	fs::remove_dir(&path).unwrap();
	fs::rename(&saved, &path).unwrap();
	assert!(matches!(reset(), Finish::ResumeMissing(_)));
	assert_eq!(env.harness_sessions.borrow().shared(name), None);
	let stored = HarnessSessions::load(env.store)
		.unwrap()
		.load_shared(env.store, None)
		.unwrap();
	assert_eq!(stored.shared(name), None);
}
