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
	rooms::{Handle, Rooms, Scope},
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

const SHARED_SESSION_LOST: &str = "The shared agent lost its session history. Send the details it needs again, or include your task handle if you saved one.";
const SHARED_SESSION_NOT_SAVED: &str =
	"The bot could not save the shared agent session. Ask the bot operator to check it before retrying.";

impl Reopened {
	pub(super) fn refusal<R: Rooms>(self, env: &Env<'_, R>, fallback: &'static str) -> &'static str {
		match self {
			Self::Gone => fallback,
			Self::SharedSessionLost => SHARED_SESSION_LOST,
			Self::SharedSessionNotSaved(error) => {
				let file = crate::bot::harness_sessions::SHARED_FILE;
				env.store.log(&format!("could not keep {file}: {error}"));
				SHARED_SESSION_NOT_SAVED
			}
			Self::Failed(why) => {
				env.store.log(&format!("could not start the agent session: {why}"));
				fallback
			}
		}
	}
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
	let (mut started, _) = start(env, origin, stem, false).await?;
	if env.config.shared_session() {
		shown_threads::turn_link::bind_shared_worker(&env.shown_threads, &started.watch);
	} else {
		started.shown = shown_threads::show(env, Some(started.watch.clone()), origin.clone(), stem, 0).await;
	}
	Ok(started)
}

/// A fresh provider waits for this receipt while setup checks the route.
pub(super) struct NewSession {
	id: String,
	confirmation: tokio::sync::oneshot::Sender<()>,
}

impl NewSession {
	pub(super) fn keep<R: Rooms>(self, env: &Env<'_, R>, origin: &Origin, scope: &Scope) -> Result<(), Reopened> {
		let mut sessions = env.harness_sessions.borrow_mut();
		let name = env.harness.name();
		if env.config.shared_session() {
			sessions
				.keep_shared(env.store, name, Some(&self.id))
				.map_err(Reopened::SharedSessionNotSaved)?;
		} else {
			sessions
				.remember_scoped(env.store, name, &origin.conversation, &self.id, Some(scope))
				.map_err(|error| Reopened::Failed(error.to_string()))?;
		}
		// The saved session can resume even if its provider has already exited.
		let _ = self.confirmation.send(());
		Ok(())
	}
}

/// Only an explicit setup request on a current DM may create a new session.
pub(super) async fn start<'a, R: Rooms>(
	env: &'a Env<'_, R>,
	origin: &Origin,
	stem: &str,
	setup: bool,
) -> Result<(Started<'a>, Option<NewSession>), Reopened> {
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
	if session.is_none() && !setup {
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
		process: Unkept::new(
			&env.threads,
			agent_stem,
			conversation.clone(),
			origin.worker_scope(shared).cloned(),
			opened.into_live(),
		),
		watch,
		shown: None,
		system,
	};
	crate::bot::fault::slow_reopen().await;
	if let Some(id) = session {
		if shared || setup {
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
		Ok((started, None))
	} else {
		let (id, confirmation) = started.process.opened().await.map_err(Reopened::Failed)?;
		Ok((started, Some(NewSession { id, confirmation })))
	}
}

/// Keep the process `started` for its conversation's next turn, which
/// closes on the idle bound as a process a turn left does.
pub fn park(started: Started<'_>) {
	let Started {
		process, shown, system, ..
	} = started;
	process.park(system, shown);
}

#[cfg(all(test, feature = "test-support"))]
#[tokio::test]
async fn a_failed_shared_save_withholds_the_provider_receipt_and_names_the_failure() {
	use crate::bot::{
		config::SessionScope,
		engine::fixture,
		harness_sessions::SHARED_FILE,
		rooms::{ConversationId, Kind},
	};
	let mut parts = fixture::parts("setup-shared-save-failure");
	parts.config.session_scope = SessionScope::Bot;
	let env = parts.env();
	std::fs::create_dir(env.store.root().join(SHARED_FILE)).unwrap();
	let scope: Scope = serde_json::from_value(serde_json::json!({
		"kind": "direct", "conversation": "dm", "grant": "a".repeat(64), "target": "b".repeat(64)
	}))
	.unwrap();
	let origin = Origin {
		conversation: ConversationId::new("dm"),
		kind: Kind::Direct,
		direct_scope: Some(scope.clone()),
	};
	let (confirmation, receipt) = tokio::sync::oneshot::channel();
	let fresh = NewSession {
		id: "fresh".into(),
		confirmation,
	};
	let failure = fresh.keep(&env, &origin, &scope).expect_err("save must fail");
	assert_eq!(failure.refusal(&env, "retry"), SHARED_SESSION_NOT_SAVED);
	assert!(receipt.await.is_err());
	assert!(env.harness_sessions.borrow().shared(env.harness.name()).is_none());
}
