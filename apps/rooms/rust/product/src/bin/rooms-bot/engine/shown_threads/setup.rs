//! Only a deliberate request on the published DM view can start a worker.
//! Discovery holds a watch, never a process or a provider session.
use super::{Env, Handle, NOT_NOW, One, Origin, Rooms, Set, Threads, VIEW_RETIRED, Watch, park, timeout, vacated};
use crate::bot::{engine::reopen, harness_sessions::SHARED_STEM};
use serde::Deserialize;
use std::time::Duration;
use tokio::time::Instant;

#[derive(Deserialize)]
#[serde(untagged, deny_unknown_fields)]
pub(super) enum Request {
	Change(Set),
	Prepare { prepare: bool },
}

impl Request {
	pub(super) fn read(one: &One, body: &[u8]) -> Result<Self, ()> {
		let request = serde_json::from_slice(body).map_err(|_| ())?;
		match &request {
			Self::Change(set) if one.thread.takes(set) => Ok(request),
			Self::Prepare { prepare: true }
				if one.origin.direct_scope.is_some() && one.thread.setup() && one.watch.is_offer() =>
			{
				Ok(request)
			}
			_ => Err(()),
		}
	}
}

pub(super) async fn start<R: Rooms>(
	env: &Env<'_, R>,
	handle: Handle,
	origin: &Origin,
	stem: &str,
) -> Result<(), &'static str> {
	timeout(crate::bot::fault::reopen_wait(), open(env, handle, origin, stem))
		.await
		.map_err(|_| "The agent did not finish loading settings. Try again.")?
}

async fn open<R: Rooms>(env: &Env<'_, R>, handle: Handle, origin: &Origin, stem: &str) -> Result<(), &'static str> {
	let scope = origin.direct_scope.as_ref().ok_or(VIEW_RETIRED)?;
	let shared = env.config.shared_session();
	let _lease = if shared {
		Some(env.shared_agent.lock().await)
	} else {
		None
	};
	let key = if shared { SHARED_STEM } else { stem };
	env.shown_threads.require_view(handle)?;
	vacated(&env.threads, key, origin.worker_scope(shared)).await;
	let _opening = Threads::opening(&env.threads, key);
	let current = async || {
		env.rooms
			.scoped_base(scope)
			.await
			.map_err(|error| {
				env.store
					.log(&format!("could not check the direct session route: {}", error.message));
				NOT_NOW
			})?
			.ok_or(VIEW_RETIRED)?;
		env.shown_threads.require_view(handle)
	};
	current().await?;
	let refuse = |failure: reopen::Reopened| failure.refusal(env, NOT_NOW);
	let bind = |watch: &Watch, fresh: Option<reopen::NewSession>| {
		{
			let mut held = env.shown_threads.held.borrow_mut();
			let one = held.iter_mut().find(|one| one.handle == handle).ok_or(VIEW_RETIRED)?;
			// Saving the session commits setup. Bind and park under the same lease
			// without another fallible operation or suspension.
			if let Some(session) = fresh {
				session.keep(env, origin, scope).map_err(refuse)?;
			}
			one.set_watch(watch);
		}
		if shared {
			super::turn_link::bind_shared_worker(&env.shown_threads, watch);
		}
		Ok(())
	};
	// A first message can win the lease while setup waits. Reuse its worker.
	if let Some(watch) = env.threads.borrow().watch(key) {
		return bind(&watch, None);
	}
	// A failing provider must not let a peer respawn it on every act.
	let now = Instant::now();
	{
		let mut held = env.shown_threads.held.borrow_mut();
		let one = held.iter_mut().find(|one| one.handle == handle).ok_or(VIEW_RETIRED)?;
		if !one.watch.is_offer() || one.retry_after.is_some_and(|at| now < at) {
			return Err(NOT_NOW);
		}
		one.retry_after = Some(now + Duration::from_secs(10));
	}
	let (mut worker, fresh) = reopen::start(env, origin, stem, true).await.map_err(refuse)?;
	current().await?;
	if !shared {
		worker.shown = Some(handle);
	}
	bind(&worker.watch, fresh)?;
	park(worker);
	Ok(())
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
}
