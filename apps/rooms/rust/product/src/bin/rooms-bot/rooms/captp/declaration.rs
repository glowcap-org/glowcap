//! Match the public model for this run against the session's room profiles.
use super::{Ask, Attached, Base, ConversationId, EffectStatus, RoomsError, attached};
use rooms_application::{content::session::workspace::Conversation, room::profile::PublicModel};
use rooms_services::session::attached::Snapshot;
use tokio::sync::Notify;

pub(super) struct Declaration {
	model: PublicModel,
	stale: Notify,
}

impl Declaration {
	pub(super) fn new(model: PublicModel) -> Self {
		Self {
			model,
			stale: Notify::new(),
		}
	}

	pub(super) fn pending<'a>(&self, snapshot: &'a Snapshot) -> Option<&'a str> {
		snapshot
			.intent
			.conversations
			.as_slice()
			.iter()
			.find_map(|row| match row {
				Conversation::Room(room) if room.profile.needs_declaration(&self.model) => room.id.text().as_str(),
				_ => None,
			})
	}

	pub(super) fn observe(&self, snapshot: &Snapshot) {
		if self.pending(snapshot).is_some() {
			self.stale.notify_one();
		}
	}

	pub(super) async fn changed(&self) {
		self.stale.notified().await;
	}

	pub(super) async fn publish(
		&self,
		session: &Attached,
		operation: &str,
		room: &ConversationId,
		base: Base,
	) -> Result<(), RoomsError> {
		let live = session.live().await?;
		let said = match live
			.view
			.command(
				operation,
				base.0,
				"declareBot",
				&[room.as_str().to_owned(), self.model.id().to_owned()],
			)
			.await
		{
			// The room says so now. A receipt the session would not take back
			// yet is one of this bot's own, which the opens' owner settles.
			Err(attached::Error::Forfeited { .. }) => Ok(EffectStatus::Committed),
			said => said,
		};
		session.answered(&live, Ask::Send, said, |_| ()).await
	}
}
