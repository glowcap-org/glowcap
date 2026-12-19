//! A settings call reserves its original view. Never retarget it to a
//! replacement, even when the host handle or workspace directory is reused.
use super::{Env, HOSTING_DEADLINE, One, Rooms, Route, SET, Shown, Watch, turn_link, within};
use crate::bot::{
	engine::reopen::{self, park},
	harness_sessions::SHARED_STEM,
	rooms::Called,
	runner::thread::{Threads, Unset, vacated},
};
use rooms_application::agents::thread::{self, Set};
use serde::Deserialize;
use std::{rc::Rc, time::Duration};
use tokio::time::{Instant, timeout};

/// Refuses a setting the agent does not offer, or a value the setting does
/// not take.
const NOT_OFFERED: &str = "The agent does not offer that setting.";
/// Refuses a change to a session the bot could not start again.
const NOT_RESUMED: &str = "The agent could not start again. Send it a message.";
const VIEW_RETIRED: &str = "This agent session view closed. Open the current session and try again.";
/// Refuses a change the agent's session cannot take now: it is not open,
/// or it still waits on earlier changes.
const NOT_NOW: &str = "The agent cannot take a change now. Try again.";
/// Refuses a change the agent refused.
const REFUSED: &str = "The agent refused the change.";
/// A change without an answer may have taken effect.
const UNANSWERED: &str = "The agent did not confirm whether the setting changed.";

#[derive(Deserialize)]
#[serde(untagged, deny_unknown_fields)]
enum Request {
	Change(Set),
	Prepare { prepare: bool },
}

impl Request {
	fn read(one: &One, body: &[u8]) -> Result<Self, ()> {
		let request = serde_json::from_slice(body).map_err(|_| ())?;
		match &request {
			Self::Change(set) if one.thread.takes(set) => Ok(request),
			Self::Prepare { prepare: true }
				if one.route.origin.direct_scope.is_some() && one.thread.setup() && one.watch.is_offer() =>
			{
				Ok(request)
			}
			_ => Err(()),
		}
	}
}

impl Shown {
	/// The change a reader's call asks of the thread whose object it names,
	/// or nothing when it names none. `refusal` refuses a call the thread's
	/// control does not take.
	pub fn take(&self, called: &Called, refusal: &'static str) -> Option<Result<Asked, &'static str>> {
		let held = self.held.borrow();
		let one = held.iter().find(|one| one.handle == called.handle)?;
		let call = &called.call;
		if call.control != SET {
			return Some(Err(refusal));
		}
		if call.verb.as_str() != thread::SET {
			return Some(Err(refusal));
		}
		let set = match Request::read(one, &call.body) {
			Ok(set) => set,
			Err(()) => return Some(Err(NOT_OFFERED)),
		};
		Some(Ok(Asked {
			route: Rc::clone(&one.route),
			watch: one.watch.clone(),
			set,
		}))
	}
}

pub struct Asked {
	route: Rc<Route>,
	watch: Watch,
	set: Request,
}

impl Asked {
	pub fn prepares(&self) -> bool {
		matches!(self.set, Request::Prepare { .. })
	}

	pub async fn settle<R: Rooms>(self, env: &Env<'_, R>) -> Result<(), &'static str> {
		match self.set {
			Request::Prepare { .. } => timeout(crate::bot::fault::reopen_wait(), self.route.idle(env, self.set))
				.await
				.map_err(|_| "The agent did not finish loading settings. Try again.")?,
			Request::Change(set) => {
				self.route.current(env).await?;
				match timeout(HOSTING_DEADLINE, self.watch.set(set)).await {
					// Only a worker that never took the change permits another attempt.
					Ok(Err(Unset::Unsent(set))) => self.route.idle(env, Request::Change(set)).await,
					answered => answer(env, answered),
				}
			}
		}
	}
}

impl Route {
	fn view<'a>(&self, held: &'a mut [One]) -> Result<&'a mut One, &'static str> {
		held.iter_mut()
			.find(|one| std::ptr::eq(self, one.route.as_ref()))
			.ok_or(VIEW_RETIRED)
	}

	async fn current<R: Rooms>(&self, env: &Env<'_, R>) -> Result<(), &'static str> {
		if let Some(scope) = &self.origin.direct_scope {
			within(HOSTING_DEADLINE, env.rooms.scoped_base(scope))
				.await
				.map_err(|error| {
					env.store
						.log(&format!("could not check the direct session route: {}", error.message));
					NOT_NOW
				})?
				.ok_or(VIEW_RETIRED)?;
		}
		self.view(&mut env.shown_threads.held.borrow_mut()).map(|_| ())
	}

	// Setup and a setting whose original process ended wait on the same
	// worker, then recheck both the installed inbox and the reserved view.
	async fn idle<R: Rooms>(&self, env: &Env<'_, R>, mut request: Request) -> Result<(), &'static str> {
		let wait = crate::bot::fault::reopen_wait();
		let shared = env.config.shared_session();
		let _lease = if shared {
			Some(timeout(wait, env.shared_agent.lock()).await.map_err(|_| UNANSWERED)?)
		} else {
			None
		};
		let key = if shared { SHARED_STEM } else { &self.stem };
		loop {
			self.view(&mut env.shown_threads.held.borrow_mut())?;
			timeout(wait, vacated(&env.threads, key, self.origin.worker_scope(shared)))
				.await
				.map_err(|_| UNANSWERED)?;
			let _opening = Threads::opening(&env.threads, key);
			self.current(env).await?;
			let watch = env.threads.borrow().watch(key);
			let Request::Change(set) = request else {
				return self.prepare(env, watch).await;
			};
			let Some(watch) = watch else {
				return self.resume(env, set, wait).await;
			};
			match timeout(HOSTING_DEADLINE, watch.set(set)).await {
				Ok(Err(Unset::Unsent(set))) => {
					request = Request::Change(set);
					env.threads.borrow_mut().let_go_parked(key);
				}
				answered => return answer(env, answered),
			}
		}
	}

	async fn prepare<R: Rooms>(&self, env: &Env<'_, R>, parked: Option<Watch>) -> Result<(), &'static str> {
		let scope = self.origin.direct_scope.as_ref().ok_or(VIEW_RETIRED)?;
		let shared = env.config.shared_session();
		let refuse = |failure: reopen::Reopened| failure.refusal(env, NOT_NOW);
		let bind = |watch: &Watch, fresh: Option<reopen::NewSession>| {
			{
				let mut held = env.shown_threads.held.borrow_mut();
				let one = self.view(&mut held)?;
				// Persistence commits the request. No suspension or fallible
				// operation separates it from binding and parking the worker.
				if let Some(session) = fresh {
					session.keep(env, &self.origin, scope).map_err(refuse)?;
				}
				one.set_watch(watch);
			}
			if shared {
				turn_link::bind_shared_worker(&env.shown_threads, watch);
			}
			Ok(())
		};
		if let Some(watch) = parked {
			return bind(&watch, None);
		}
		let now = Instant::now();
		{
			let mut held = env.shown_threads.held.borrow_mut();
			let one = self.view(&mut held)?;
			if !one.watch.is_offer() || one.retry_after.is_some_and(|at| now < at) {
				return Err(NOT_NOW);
			}
			one.retry_after = Some(now + Duration::from_secs(10));
		}
		let (mut worker, fresh) = reopen::start(env, &self.origin, &self.stem, true)
			.await
			.map_err(refuse)?;
		self.current(env).await?;
		if !shared {
			worker.shown = Some(self.view(&mut env.shown_threads.held.borrow_mut())?.handle);
		}
		bind(&worker.watch, fresh)?;
		park(worker);
		Ok(())
	}

	async fn resume<R: Rooms>(&self, env: &Env<'_, R>, set: Set, wait: Duration) -> Result<(), &'static str> {
		let (mut started, _) = timeout(wait, reopen::start(env, &self.origin, &self.stem, false))
			.await
			.map_err(|_| UNANSWERED)?
			.map_err(|failure| failure.refusal(env, NOT_RESUMED))?;
		let shared = env.config.shared_session();
		if shared {
			turn_link::bind_shared_worker(&env.shown_threads, &started.watch);
		} else {
			let mut opening = started.watch.reported.clone();
			if !matches!(timeout(wait, opening.changed()).await, Ok(Ok(()))) {
				return Err(UNANSWERED);
			}
		}
		// Never publish a new view on behalf of a retired setting request.
		if let Err(retired) = self.current(env).await {
			if shared {
				park(started);
			}
			return Err(retired);
		}
		if !shared {
			let mut held = env.shown_threads.held.borrow_mut();
			let one = self.view(&mut held)?;
			one.set_watch(&started.watch);
			started.shown = Some(one.handle);
		}
		let result = answer(env, timeout(HOSTING_DEADLINE, started.watch.set(set)).await);
		park(started);
		result
	}
}

/// What a reader hears of an agent's answer to a change.
fn answer<R: Rooms>(
	env: &Env<'_, R>,
	answered: Result<Result<(), Unset>, tokio::time::error::Elapsed>,
) -> Result<(), &'static str> {
	match answered {
		Ok(Ok(())) => Ok(()),
		Ok(Err(Unset::NotNow)) => Err(NOT_NOW),
		Ok(Err(Unset::Unsent(_))) => Err(NOT_RESUMED),
		Ok(Err(Unset::Refused(why))) => {
			env.store.log(&format!("the agent refused a setting change: {why}"));
			Err(REFUSED)
		}
		Ok(Err(Unset::Unanswered)) | Err(_) => Err(UNANSWERED),
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn setup_cannot_carry_a_prompt_or_a_setting_change() {
		for body in [
			r#"{"prepare":true,"prompt":"hello"}"#,
			r#"{"prepare":true,"id":"model","value":"large"}"#,
			r#"{"prepare":"true"}"#,
		] {
			assert!(serde_json::from_str::<Request>(body).is_err(), "{body}");
		}
	}

	#[cfg(feature = "test-support")]
	#[tokio::test]
	async fn a_setting_waiting_for_the_shared_worker_rechecks_its_view() {
		use super::super::{Kind, Origin, routes::inspect};
		use crate::bot::{
			config::SessionScope,
			engine::fixture,
			rooms::{ConversationId, PublicationRoutes},
		};
		use futures_util::FutureExt;
		use rooms_application::content::session::workspace::Intent;
		use rooms_services::session::attached::Snapshot;
		use serde_json::json;

		let mut parts = fixture::parts("shared-room-setting-view-retired");
		parts.config.session_scope = SessionScope::Bot;
		std::fs::write(parts.scratch.join("session/hosting"), "").unwrap();
		let env = parts.env();
		let stem = "room";
		let origin = Origin {
			conversation: ConversationId::new(stem),
			kind: Kind::Room,
			direct_scope: None,
		};
		turn_link::shared_view(&env, Watch::closed_for_test(), &origin, stem, None);
		let view = turn_link::ready(&env, 0, 0).pop().unwrap();
		turn_link::show(&env, view).await;
		let handle = env.shown_threads.held.borrow()[0].handle;

		let opening = Threads::opening(&env.threads, SHARED_STEM);
		let set = serde_json::from_value(json!({"id": "model", "value": "large"})).unwrap();
		let route = env.shown_threads.held.borrow()[0].route.clone();
		let mut setting = std::pin::pin!(route.idle(&env, Request::Change(set)));
		assert!(setting.as_mut().now_or_never().is_none());

		let routes = PublicationRoutes::new(
			1,
			handle.connection + 1,
			"8".repeat(64),
			Snapshot {
				revision: 1,
				intent: Intent::empty(),
			},
		);
		inspect(&env.shown_threads, &routes);
		assert!(env.shown_threads.held.borrow().is_empty());
		// Simulate the same handle and workspace coordinates being reissued.
		// A queued call belongs only to the retired allocation.
		let mut replacement = env.shown_threads.retiring.borrow_mut().pop().unwrap().view;
		replacement.route = Rc::new(Route {
			origin,
			stem: stem.to_owned(),
		});
		env.shown_threads.held.borrow_mut().push(replacement);
		drop(opening);

		assert_eq!(setting.await, Err(VIEW_RETIRED));
	}
}
