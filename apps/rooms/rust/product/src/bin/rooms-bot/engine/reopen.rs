//! Start the process of a session the bot closed on its idle bound, so a
//! change of settings no turn asked reaches the agent. The process resumes
//! the stored session with no prompt, reports into the session's standing
//! object, and waits parked for the conversation's next turn like one a turn
//! left.
use super::{
	Env,
	shown_threads::{self, Origin},
};
use crate::bot::{
	act,
	error::Error,
	harness::{Resume, Turn},
	home, prompt,
	rooms::{Handle, Rooms},
	runner::{
		Place, Whose,
		thread::{self, ResumeFailure, Unkept, Watch},
	},
};
use std::time::Duration;
use tokio::sync::watch;

/// How long a session that starts again has to open before the change that
/// started it is refused.
pub const REOPEN_WAIT: Duration = Duration::from_secs(20);

/// Why a session could not start again.
pub enum Reopened {
	/// The bot holds no session to resume.
	Gone,
	/// The provider confirmed the saved shared session is gone and the bot cleared it.
	SharedSessionLost,
	/// The provider confirmed the loss, but the bot could not save the reset.
	SharedSessionNotSaved(Error),
	/// The process did not start, or the session did not open.
	Failed(String),
}

/// A session's process started again: the process, its view, the object it
/// reports into, and the instructions it opened with. The process is let go
/// of when this drops unparked.
pub struct Started<'a> {
	process: Unkept<'a>,
	pub watch: Watch,
	pub(super) shown: Option<Handle>,
	system: String,
}

/// Start the process of the session whose records `stem` names, in the
/// conversation of `origin`, and show it in the session's object. Its
/// [`Watch`] takes the change, and [`park`] keeps the process for the
/// conversation's next turn.
pub async fn reopen<'a, R: Rooms>(env: &'a Env<'_, R>, origin: &Origin, stem: &str) -> Result<Started<'a>, Reopened> {
	let mut started = start(env, origin, stem, None).await?;
	if env.config.shared_session() {
		shown_threads::turn_link::bind_shared_worker(&env.shown_threads, &started.watch);
	} else {
		started.shown = shown_threads::show(env, Some(started.watch.clone()), origin.clone(), stem, 0).await;
	}
	Ok(started)
}

/// Only an explicit setup request on a current DM may create a new session.
pub(super) async fn start<'a, R: Rooms>(
	env: &'a Env<'_, R>,
	origin: &Origin,
	stem: &str,
	setup: Option<Handle>,
) -> Result<Started<'a>, Reopened> {
	let conversation = &origin.conversation;
	let name = env.harness.name();
	let shared = env.config.shared_session();
	let session = {
		let sessions = env.harness_sessions.borrow();
		if shared {
			sessions.shared(name)
		} else if origin.direct_scope.is_none() || sessions.scope(name, conversation) == origin.direct_scope.as_ref() {
			sessions.get(name, conversation)
		} else {
			None
		}
		.map(str::to_owned)
	};
	if session.is_none() && setup.is_none() {
		return Err(Reopened::Gone);
	}
	let whose = if shared {
		Whose::Shared
	} else {
		Whose::Conversation { id: conversation, stem }
	};
	let agent_stem = whose.record();
	let chosen = session.as_deref().map_or_else(Default::default, |id| env.chosen_in(id));
	let failed = |error: Error| Reopened::Failed(error.to_string());
	let managed_workdir = env.store.workdir(stem).map_err(failed)?;
	let workdir = env
		.config
		.prepare_agent_directory(env.store.root(), &managed_workdir)
		.map_err(failed)?;
	let inbox = crate::bot::inbox::reach(env.store.root(), shared, &workdir, &managed_workdir);
	let groups = env.store.groups().map_err(failed)?;
	let state = env.store.harness_state(name, agent_stem);
	let turn_file = env.store.turn_file(agent_stem).map_err(failed)?;
	let home = home::path(env.store.root());
	let instructions = match &env.config.instructions {
		Some(path) => Some(crate::bot::config::instructions(path).map_err(failed)?),
		None => None,
	};
	let system = prompt::system(&prompt::Facts {
		config: env.config,
		home: &home,
		conversation,
		kind: origin.kind,
		scheduled_check_ins: env.harness.checks_in(),
		instructions: instructions.as_deref(),
	});
	let mut invocation = env.harness.invocation(&Turn {
		prompt: "",
		system: &system,
		session: session.as_ref().map(|id| Resume { id: id.clone(), chosen }),
		workdir: &workdir,
		home: &home,
		inbox: inbox.as_ref(),
		state: &state,
		model: env.config.model.as_deref(),
		permission: env.config.permission,
		extensions: env.config.extensions,
		check_in: false,
	});
	if shared {
		invocation.thread.separate_audience();
	}
	invocation.carry_turn(act::turn_environment(
		env.store.root(),
		&turn_file,
		&home,
		(!shared).then(|| conversation.as_str()),
	));
	let log = env.store.logger();
	let place = Place {
		workdir: &workdir,
		groups: &groups,
		whose,
		log: &log,
		chosen: &env.chosen,
	};
	let (_keep, mut shutdown) = watch::channel(false);
	let opened = match session {
		Some(_) => thread::open(invocation, crate::bot::fault::thread_idle(), &place, &mut shutdown),
		None => thread::open_for_turn(
			invocation,
			crate::bot::fault::thread_idle(),
			&place,
			&mut shutdown,
			true,
		),
	};
	let opened = match opened {
		Ok(Ok(opened)) => opened,
		Ok(Err(_)) => return Err(Reopened::Failed("the agent did not start".into())),
		Err(error) => return Err(failed(error)),
	};
	let watch = opened.watch();
	let mut started = Started {
		process: Unkept::new(&env.threads, agent_stem, conversation.clone(), opened.into_live()),
		watch,
		shown: None,
		system,
	};
	crate::bot::fault::slow_reopen().await;
	if let Some(id) = session {
		if shared || setup.is_some() {
			match started.process.resumed(&id).await {
				Ok(()) => {}
				Err(ResumeFailure::Missing(detail)) if shared => {
					env.store
						.log(&format!("the shared agent session was not found: {detail}"));
					env.clear_missing_shared_session()
						.map_err(Reopened::SharedSessionNotSaved)?;
					return Err(Reopened::SharedSessionLost);
				}
				Err(ResumeFailure::Missing(detail) | ResumeFailure::Unconfirmed(detail)) => {
					return Err(Reopened::Failed(detail));
				}
			}
		}
	} else {
		let (id, confirmation) = started.process.opened().await.map_err(Reopened::Failed)?;
		let scope = origin.direct_scope.as_ref().ok_or(Reopened::Gone)?;
		let handle = setup.ok_or(Reopened::Gone)?;
		if !matches!(env.rooms.scoped_base(scope).await, Ok(Some(_))) || env.shown_threads.require_view(handle).is_err()
		{
			return Err(Reopened::Gone);
		}
		// The opening lease still excludes other turns on this session.
		let mut sessions = env.harness_sessions.borrow_mut();
		if shared {
			sessions
				.keep_shared(env.store, name, Some(&id))
				.map_err(Reopened::SharedSessionNotSaved)?;
		} else {
			sessions
				.remember_scoped(env.store, name, conversation, &id, Some(scope))
				.map_err(failed)?;
		}
		let _ = confirmation.send(());
	}
	Ok(started)
}

/// Keep the process `started` for its conversation's next turn, which
/// closes on the idle bound as a process a turn left does.
pub fn park(started: Started<'_>) {
	let Started {
		process, shown, system, ..
	} = started;
	process.park(system, shown);
}
