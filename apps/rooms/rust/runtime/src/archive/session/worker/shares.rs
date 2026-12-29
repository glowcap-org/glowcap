//! Durable shares belong to the selected archive peer, which outlives this
//! session and answers for them.
use super::*;

impl<B: Backend, P: Platform> Worker<B, P> {
	pub(super) async fn issue_share(
		&mut self,
		share: rooms_application::archive::shares::Share,
	) -> Result<String, Error> {
		match &self.targets.selected {
			Selection::Peer(peer) => peer.archive.share(&share).await.map_err(Error::peer),
			Selection::Unavailable(_) => Err(peer_unavailable()),
			Selection::Local => Err(Error::refused(
				"a selected archive peer is required to issue a durable share",
			)),
		}
	}
	pub(super) async fn revoke_share(&mut self, id: String) -> Result<bool, Error> {
		match &self.targets.selected {
			Selection::Peer(peer) => peer.archive.revoke_share(&id).await.map_err(Error::peer),
			Selection::Unavailable(_) => Err(peer_unavailable()),
			Selection::Local => Err(Error::refused(
				"a selected archive peer is required to revoke a durable share",
			)),
		}
	}
}
