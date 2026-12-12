//! Live hosting stays on the connection that created each object.
use super::{
	Ask, Attached, DirectCall, DirectRetirement, DirectWork, Handle, HostPlatform, Hosting, LineLink, Live, RoomsError,
	RoomsErrorKind,
};
use crate::bot::rooms::Scope;
use rooms_application::content::session::{records::continuation::Route, workspace::Conversation};
use rooms_glowcap::client::direct::continuation::Offer;

pub(super) const DIRECT_CALLS: usize = 8;

impl Attached {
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
		let live = match of {
			None => self.live().await?,
			Some(handle) => {
				let held = self.connection.borrow().clone();
				held.filter(|live| live.number == handle.connection)
					.ok_or_else(|| RoomsError::new(RoomsErrorKind::Refused, HOSTING_ENDED))?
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
			Err(cause) => Err(RoomsError::new(RoomsErrorKind::Refused, cause)),
		}
	}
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
