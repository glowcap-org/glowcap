//! A process hosts live objects in the session it is attached to, and
//! follows the objects its lines link.
use super::{Deadline, Error, Tasks, View};
use glowcap::Ref;
use rooms_application::live::following::{ChildStamp, Wanted};
use rooms_glowcap::client::workspace::{Follow, Hosting};

impl<D: Deadline + Tasks + Clone + 'static> View<D> {
	/// Publish the watch returned by this workspace's exact direct inbox.
	pub async fn publish_direct_thread(
		&self,
		route: rooms_application::content::session::custody::Coordinate,
		link: &str,
		present: bool,
	) -> Result<(), Error> {
		self.settled(self.workspace.publish_direct_thread(route, link, present).await)
			.await
	}
	/// Host live objects in this session under this view's access. Each
	/// call to a control of one arrives at `inbox` as
	/// `rooms_glowcap::live::CALL`, for the process to settle. The hosting
	/// lasts as the access and this connection do, and what it opened does
	/// not survive the session's restart.
	pub async fn live_hosting(&self, inbox: &Ref) -> Result<Hosting<D>, Error> {
		self.settled(self.workspace.live_hosting(inbox).await).await
	}
	/// Follow the object a line links, read as the kind the line gave it,
	/// at a depth. The session keeps the follow while it is read.
	pub async fn live_following(&self, wanted: &Wanted) -> Result<Follow<D>, Error> {
		self.settled(self.workspace.live_following(wanted).await).await
	}
	/// Follow the object as `live_following` does, through a hold that also
	/// calls the controls its copy names. Only an access that may interact
	/// is answered one.
	pub async fn live_calling(&self, wanted: &Wanted) -> Result<Follow<D>, Error> {
		self.settled(self.workspace.live_calling(wanted).await).await
	}
	/// Follow a child selected from the parent copy the session showed.
	pub async fn live_child(&self, wanted: &Wanted, parent: ChildStamp, calls: bool) -> Result<Follow<D>, Error> {
		self.settled(self.workspace.live_child(wanted, parent, calls).await)
			.await
	}
}
