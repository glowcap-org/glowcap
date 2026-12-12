//! Live hosting stays on the connection that created each object.
use super::{Ask, Attached, Conversation, Handle, HostPlatform, Hosting, LineLink, Live, RoomsError, RoomsErrorKind};

impl Attached {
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
		let hosting = match live.hosting(&self.calls).await {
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

/// Says an object's connection ended, and its hosting with it.
pub(super) const HOSTING_ENDED: &str = "the object ended with the connection that hosted it";

/// The link a line carries to the object of `kind` the session shared as
/// `name`.
pub(super) fn link(kind: &str, locator: &glowcap::Locator, name: &str) -> Result<LineLink, RoomsError> {
	let link = glowcap::format_sturdyref(locator, name.as_bytes(), glowcap::CaptpVersion::V1_0)
		.map_err(|error| RoomsError::new(RoomsErrorKind::Refused, format!("the {kind}'s link: {error}")))?;
	LineLink::new(kind, &link).map_err(|invalid| RoomsError::new(RoomsErrorKind::Refused, invalid))
}
