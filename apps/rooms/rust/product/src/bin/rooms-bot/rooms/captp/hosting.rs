//! Live hosting stays on the connection that created each object.
use super::{
	Ask, Attached, DirectCall, DirectRetirement, DirectWork, Handle, HostPlatform, Hosted, Hosting, LineLink, Live,
	Rooms, RoomsError, RoomsErrorKind, Share,
};
use crate::bot::rooms::{OpenLiveError, Scope, Transcript, TranscriptHostError};
use rooms_application::{
	agents::thread::Thread,
	content::session::{records::continuation::Route, workspace::Conversation},
};
use rooms_glowcap::client::direct::continuation::Offer;
use std::{cell::Cell, time::Duration};
use tokio::time::{Instant, timeout_at};

pub(super) const DIRECT_CALLS: usize = 8;

impl Attached {
	pub(super) async fn host_shown<K: super::super::Live>(
		&self,
		state: &K,
		share: &Share,
	) -> Result<Hosted, RoomsError> {
		let handle = self.open(state, None).await?;
		match self.share::<K>(handle, share, None).await {
			Ok(share) => Ok(Hosted {
				handle,
				link: share.link,
			}),
			Err(unlinked) => {
				if let Err(error) = self.withdraw(handle).await {
					// tolerant: the session ends the object with the connection.
					self.log.line(&format!(
						"withdrawing a {} that was not linked: {}",
						K::KIND,
						error.message
					));
				}
				Err(unlinked)
			}
		}
	}

	pub(super) async fn host_turn_transcript(
		&self,
		state: &Transcript,
		share: &Share,
		until: Instant,
	) -> Result<Hosted, TranscriptHostError> {
		let handle = self
			.open_before(state, None, until, RoomsError::transcript_host_timed_out)
			.await
			.map_err(TranscriptHostError::Open)?;
		if Instant::now() >= until {
			return Err(TranscriptHostError::Unlinked {
				handle,
				error: RoomsError::transcript_host_timed_out(),
			});
		}
		let share = timeout_at(until, self.share::<Transcript>(handle, share, None))
			.await
			.unwrap_or_else(|_| Err(RoomsError::transcript_host_timed_out()))
			.map_err(|error| TranscriptHostError::Unlinked { handle, error })?;
		Ok(Hosted {
			handle,
			link: share.link,
		})
	}

	pub(super) async fn open_standing(&self, state: &Thread, limit: Duration) -> Result<Handle, OpenLiveError> {
		self.open_before(state, None, Instant::now() + limit, RoomsError::standing_open_timed_out)
			.await
	}

	pub(super) async fn open_operator_on(
		&self,
		state: &rooms_application::agents::bot::Bot,
		connection: u64,
		limit: Duration,
	) -> Result<Handle, OpenLiveError> {
		self.open_before(
			state,
			Some(connection),
			Instant::now() + limit,
			RoomsError::operator_open_timed_out,
		)
		.await
	}

	async fn open_before<K: super::super::Live>(
		&self,
		state: &K,
		connection: Option<u64>,
		until: Instant,
		timed_out: impl FnOnce() -> RoomsError,
	) -> Result<Handle, OpenLiveError> {
		let issued_on = Cell::new(None);
		let open = self.hosting_on(connection, async |live, hosting| {
			// Keep the exact owner if the outer deadline drops this call
			// while the host may still be opening the object.
			issued_on.set(Some(live.number));
			match hosting.open(state, None).await {
				Ok(object) => Ok(Handle {
					connection: live.number,
					object,
				}),
				Err(cause) => {
					if open_was_refused(&cause) {
						issued_on.set(None);
					}
					Err(cause)
				}
			}
		});
		let opened = timeout_at(until, open).await.unwrap_or_else(|_| Err(timed_out()));
		opened.map_err(|error| match issued_on.get() {
			Some(connection) => OpenLiveError::Unconfirmed { connection, error },
			None => OpenLiveError::Failed(error),
		})
	}

	pub(super) async fn pending_direct_work(&self) -> DirectWork {
		let next = self.direct_called.lock().await.recv().await;
		match next {
			Some(next) => next,
			None => std::future::pending().await,
		}
	}

	pub(super) async fn retire_pending_direct(&self, request: DirectRetirement) -> Result<(), RoomsError> {
		let DirectRetirement { handle, scope, turn } = request;
		let unregister = self.hosting(Some(handle), async |_, hosting| {
			hosting.retire_direct_continuation(handle.object, turn).await
		});
		let notify = async {
			let live = self
				.connection
				.borrow()
				.clone()
				.filter(|live| live.number == handle.connection)
				.ok_or_else(|| RoomsError::new(RoomsErrorKind::Refused, HOSTING_ENDED))?;
			let snapshot = self
				.answered(&live, Ask::Read, live.view.posting_snapshot().await, |view| view)
				.await?;
			let route = direct_route(&snapshot, scope.conversation())
				.filter(|_| scope.matches(&live.grant, &snapshot))
				.ok_or_else(|| RoomsError::new(RoomsErrorKind::Refused, "the direct continuation route retired"))?;
			self.answered(
				&live,
				Ask::Send,
				live.view.retire_direct_offer(route, turn).await,
				|()| (),
			)
			.await
		};
		let (unregistered, notified) = tokio::join!(unregister, notify);
		unregistered.and(notified)
	}

	pub(super) async fn offer_pending_direct(
		&self,
		scope: &Scope,
		handle: Handle,
		offer: &Offer,
	) -> Result<(), RoomsError> {
		let live = self.live().await?;
		if live.number != handle.connection {
			return Err(RoomsError::new(RoomsErrorKind::Refused, HOSTING_ENDED));
		}
		let snapshot = self
			.answered(&live, Ask::Read, live.view.posting_snapshot().await, |view| view)
			.await?;
		let route = direct_route(&snapshot, scope.conversation())
			.filter(|_| scope.matches(&live.grant, &snapshot))
			.ok_or_else(|| RoomsError::new(RoomsErrorKind::Refused, "the original direct route is unavailable"))?;
		self.hosting(Some(handle), async |_, hosting| {
			hosting.register_direct_continuation(handle.object, offer.turn).await
		})
		.await?;
		self.answered(
			&live,
			Ask::Send,
			live.view.offer_direct_continuation(route.access, offer).await,
			|()| (),
		)
		.await
	}

	pub(super) async fn verify_direct_destination(&self, call: &DirectCall) -> Result<Scope, RoomsError> {
		let live = self
			.connection
			.borrow()
			.clone()
			.filter(|live| live.number == call.handle.connection)
			.ok_or_else(|| RoomsError::new(RoomsErrorKind::Refused, HOSTING_ENDED))?;
		let conversation = call
			.request
			.conversation
			.text()
			.as_str()
			.ok_or_else(|| RoomsError::new(RoomsErrorKind::Refused, "invalid direct destination"))?;
		let snapshot = self
			.answered(&live, Ask::Read, live.view.posting_snapshot().await, |view| view)
			.await?;
		if direct_route(&snapshot, conversation) != Some(call.request.route) {
			return Err(RoomsError::new(
				RoomsErrorKind::Refused,
				"the direct destination retired",
			));
		}
		Scope::held(&live.grant, conversation, &snapshot)
			.ok_or_else(|| RoomsError::new(RoomsErrorKind::Refused, "the direct destination is unavailable"))
	}

	pub(super) async fn publish_peer_thread(
		&self,
		handle: Handle,
		scope: &crate::bot::rooms::Scope,
		link: &LineLink,
		present: bool,
	) -> Result<(), RoomsError> {
		use rooms_application::content::session::custody::{Coordinate, Role};
		let live = self.live().await?;
		if live.number != handle.connection {
			return Err(RoomsError::new(RoomsErrorKind::Refused, HOSTING_ENDED));
		}
		let snapshot = match live.view.posting_snapshot().await {
			Ok(snapshot) => snapshot,
			Err(error) => return Err(self.failed(&live, error, Ask::Read).await),
		};
		let route = snapshot
			.intent
			.conversations
			.as_slice()
			.iter()
			.find_map(|row| match row {
				Conversation::Direct(row) if row.id.text().as_str() == Some(scope.conversation()) => {
					row.installed_access()
				}
				_ => None,
			});
		let route = route
			.filter(|_| scope.matches(&live.grant, &snapshot))
			.ok_or_else(|| RoomsError::new(RoomsErrorKind::Refused, "the original direct route is unavailable"))?;
		self.answered(
			&live,
			Ask::Send,
			live.view
				.publish_direct_thread(Coordinate::new(Role::DirectAccess, route), link.link(), present)
				.await,
			|()| (),
		)
		.await
	}

	/// Ask the hosting of a connection: the one that hosts `of`, or the
	/// current one for an object not hosted yet. An object whose
	/// connection ended is refused without a dial or a call. A connection the
	/// ask shows gone is dropped so the next call dials again.
	pub(super) async fn hosting<T>(
		&self,
		of: Option<Handle>,
		ask: impl AsyncFnOnce(&Live, &Hosting<HostPlatform>) -> Result<T, rooms_glowcap::client::Error>,
	) -> Result<T, RoomsError> {
		self.hosting_on(of.map(|handle| handle.connection), ask).await
	}

	async fn hosting_on<T>(
		&self,
		connection: Option<u64>,
		ask: impl AsyncFnOnce(&Live, &Hosting<HostPlatform>) -> Result<T, rooms_glowcap::client::Error>,
	) -> Result<T, RoomsError> {
		let live = match connection {
			None => self.live().await?,
			Some(connection) => {
				let held = self.connection.borrow().clone();
				held.filter(|live| live.number == connection)
					.ok_or_else(|| RoomsError::gone_live_object(HOSTING_ENDED))?
			}
		};
		let hosting = match live.hosting(&self.calls, &self.direct_calls).await {
			Ok(hosting) => hosting,
			Err(cause) => return Err(self.failed(&live, cause, Ask::Send).await),
		};
		match ask(&live, hosting).await {
			Ok(answer) => Ok(answer),
			Err(cause) if cause.connection_failed() => {
				self.forget(&live, &cause).await;
				Err(RoomsError::new(RoomsErrorKind::Unreachable, cause))
			}
			Err(cause) => Err(hosting_refusal(cause)),
		}
	}
}

fn hosting_refusal(cause: rooms_glowcap::client::Error) -> RoomsError {
	use rooms_glowcap::client::Error::{Binding, RefusedObservation};

	RoomsError {
		code: match &cause {
			Binding(_) | RefusedObservation(_) => cause.failure_code(),
			_ => None,
		},
		..RoomsError::new(RoomsErrorKind::Refused, cause)
	}
}

fn open_was_refused(cause: &rooms_glowcap::client::Error) -> bool {
	use rooms_application::failure::FailureCode::{LiveObjectGone, LiveObjectPaused};
	use rooms_glowcap::client::Error::Binding;

	cause.known_absent()
		|| matches!(cause, Binding(_) if matches!(cause.failure_code(), Some(LiveObjectGone | LiveObjectPaused)))
}

fn direct_route(snapshot: &rooms_services::session::attached::Snapshot, conversation: &str) -> Option<Route> {
	snapshot
		.intent
		.conversations
		.as_slice()
		.iter()
		.find_map(|row| match row {
			Conversation::Direct(row) if row.id.text().as_str() == Some(conversation) => Some(Route {
				access: row.installed_access()?,
				inbox: row.inbox?,
			}),
			_ => None,
		})
}

/// Says an object's connection ended, and its hosting with it.
pub(super) const HOSTING_ENDED: &str = "the object ended with the connection that hosted it";

/// The link a line carries to the object of `kind` the session shared as
/// `name`.
pub(super) fn link(kind: &str, locator: &glowcap::Locator, name: &str) -> Result<LineLink, RoomsError> {
	let link = glowcap::format_sturdyref(locator, name.as_bytes(), glowcap::CaptpVersion::V1_0)
		.map_err(|error| RoomsError::new(RoomsErrorKind::Refused, format!("the {kind}'s link: {error}")))?;
	LineLink::new(kind, &link).map_err(|invalid| RoomsError::new(RoomsErrorKind::Refused, invalid))
}

#[cfg(test)]
#[test]
fn only_a_peer_refusal_can_establish_that_a_hosted_object_is_gone() {
	use rooms_application::failure::FailureCode::{LiveObjectGone, LiveObjectPaused};
	use rooms_glowcap::client::Error::{Observation, RefusedObservation, SourceRead};

	let gone = LiveObjectGone.line("the object is gone");
	assert!(hosting_refusal(RefusedObservation(gone.clone())).live_object_gone());
	assert!(!hosting_refusal(Observation(gone.clone())).live_object_gone());
	assert!(!hosting_refusal(SourceRead(gone)).live_object_gone());
	assert!(!hosting_refusal(RefusedObservation(LiveObjectPaused.line("paused"))).live_object_gone());
}

#[cfg(test)]
#[test]
fn a_failed_open_observation_does_not_prove_that_the_host_refused_it() {
	use rooms_application::failure::FailureCode::AdmissionBusy;
	use rooms_glowcap::client::Error::{Observation, RefusedObservation, RequestTimedOut};

	let full = AdmissionBusy.line("the host has no room to open it");
	assert!(!open_was_refused(&RequestTimedOut("open")));
	assert!(!open_was_refused(&Observation(full.clone())));
	assert!(open_was_refused(&RefusedObservation(full)));
}
