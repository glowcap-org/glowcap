//! Standing thread publications use the same current attachment and exact room
//! seat as the bot's ordinary conversation calls.
use super::{Ask, Attached, ConversationId, HOSTING_ENDED, Handle, RoomWatch, RoomsError, RoomsErrorKind};
use rooms_application::{
	content::session::{
		custody::{FieldKey, RoomSeat},
		workspace::Conversation,
	},
	room::threads::PublicationKey,
};
use rooms_services::session::attached::Snapshot;
use std::{
	cell::RefCell,
	collections::{BTreeMap, BTreeSet},
};
use tokio::sync::Notify;

#[derive(Default)]
pub(super) struct Seats {
	current: RefCell<BTreeMap<String, FieldKey<RoomSeat>>>,
	changed: RefCell<BTreeSet<ConversationId>>,
	news: Notify,
}

impl Seats {
	/// The activity reader already snapshots on room activity. Compare exact
	/// held seat keys here so a reseated room can rebind a standing share
	/// without waiting for another prompt or polling while nothing moves.
	pub(super) fn observe(&self, snapshot: &Snapshot) {
		let seats: BTreeMap<_, _> = snapshot
			.intent
			.conversations
			.as_slice()
			.iter()
			.filter_map(|row| {
				let Conversation::Room(row) = row else { return None };
				Some((row.id.text().as_str()?.to_owned(), row.seat?))
			})
			.collect();
		let mut prior = self.current.borrow_mut();
		let mut changed = self.changed.borrow_mut();
		for (id, seat) in &seats {
			if prior.get(id) != Some(seat) {
				changed.insert(ConversationId::new(id));
			}
		}
		*prior = seats;
		if !changed.is_empty() {
			self.news.notify_one();
		}
	}

	pub(super) async fn next(&self) -> Vec<ConversationId> {
		loop {
			let changed = std::mem::take(&mut *self.changed.borrow_mut());
			if !changed.is_empty() {
				return changed.into_iter().collect();
			}
			self.news.notified().await;
		}
	}
}

pub(super) async fn publish(
	attached: &Attached,
	handle: Handle,
	conversation: &ConversationId,
	key: &PublicationKey,
	watch: &mut RoomWatch,
) -> Result<(), RoomsError> {
	let live = attached.live().await?;
	if live.number != handle.connection {
		return Err(RoomsError::new(RoomsErrorKind::Refused, HOSTING_ENDED));
	}
	let seat = attached
		.answered(
			&live,
			Ask::Send,
			live.view.thread_publication_seat(conversation.as_str()).await,
			|seat| seat,
		)
		.await?;
	let lifetime = match &watch.observation {
		Some((prior, lifetime)) if *prior == seat => lifetime,
		_ => {
			let id = watch.shared.id;
			let lifetime = attached
				.hosting(Some(handle), async |_, hosting| hosting.share_lifetime(id).await)
				.await?;
			&watch.observation.insert((seat, lifetime)).1
		}
	};
	attached
		.answered(
			&live,
			Ask::Send,
			live.view
				.publish_thread(conversation.as_str(), seat, key, &watch.shared.link, lifetime)
				.await,
			|()| (),
		)
		.await
}
