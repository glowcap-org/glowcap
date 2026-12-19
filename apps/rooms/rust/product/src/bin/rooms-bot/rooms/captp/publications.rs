//! Standing thread publications use the same current attachment and exact room
//! seat as the bot's ordinary conversation calls.
use super::{Ask, Attached, Base, ConversationId, HOSTING_ENDED, Handle, RoomWatch, RoomsError, RoomsErrorKind, names};
use crate::bot::rooms::PublicationRoutes;
use rooms_application::{
	content::session::{
		custody::{FieldKey, RoomSeat},
		workspace::Conversation,
	},
	room::threads::PublicationKey,
};
use rooms_services::session::attached::Snapshot;
use std::{
	cell::{Cell, RefCell},
	collections::{BTreeMap, BTreeSet},
};
use tokio::sync::Notify;

#[derive(Default)]
pub(super) struct Seats {
	current: RefCell<BTreeMap<String, FieldKey<RoomSeat>>>,
	changed: RefCell<BTreeSet<ConversationId>>,
	news: Notify,
	probe: Cell<Option<u64>>,
	routes: RefCell<Option<PublicationRoutes>>,
	probed: Notify,
}

impl Seats {
	pub(super) fn probe(&self) -> u64 {
		let probe = self.probe.get().unwrap_or_default();
		self.probe.set(Some(probe));
		probe
	}

	/// Stamp the start of a read, so a result cannot retire a view
	/// admitted while that read was in flight.
	pub(super) fn begin_probe(&self) -> Option<u64> {
		let probe = self.probe.get()?.saturating_add(1);
		self.probe.set(Some(probe));
		Some(probe)
	}

	pub(super) fn complete_probe(&self, routes: PublicationRoutes) {
		*self.routes.borrow_mut() = Some(routes);
		self.probed.notify_one();
	}

	pub(super) async fn routes(&self) -> PublicationRoutes {
		loop {
			if let Some(routes) = self.routes.borrow_mut().take() {
				return routes;
			}
			self.probed.notified().await;
		}
	}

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

pub(super) async fn undeclared_room(attached: &Attached) -> Result<Option<(ConversationId, Base)>, RoomsError> {
	let live = attached.live().await?;
	let probe = attached.publications.begin_probe();
	let snapshot = match live.view.snapshot().await {
		Ok(snapshot) => snapshot,
		Err(cause) => return Err(attached.failed(&live, cause, Ask::Read).await),
	};
	let room = names::undeclared_room_name(snapshot.intent.conversations.as_slice(), &attached.model)
		.map(|room| (ConversationId::new(room), Base(snapshot.revision)));
	if let Some(probe) = probe
		&& attached
			.connection
			.borrow()
			.as_ref()
			.is_some_and(|current| current.number == live.number)
	{
		attached
			.publications
			.complete_probe(PublicationRoutes::new(probe, live.number, live.grant.clone(), snapshot));
	}
	Ok(room)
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
