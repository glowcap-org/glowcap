//! The existing activity batch wakes a scalar read. A quiet room holds no
//! additional workspace operation open, even while a question is pending.
use super::{ConversationId, Live};
use crate::bot::runner::{AskerPresence, AskerWatch};
use rooms_application::room::author::Author;
use rooms_glowcap::client::workspace::RoomAuthorPresence;
use rooms_platform::HostPlatform;
use rooms_services::session::attached;
use std::{
	cell::{Cell, RefCell},
	collections::BTreeMap,
	rc::{Rc, Weak},
};
use tokio::sync::{Notify, mpsc, oneshot, watch};

#[derive(Default)]
pub(super) struct Readers(RefCell<BTreeMap<(ConversationId, Author), Weak<Reader>>>);

struct Reader {
	current: watch::Sender<AskerPresence>,
	changed: Notify,
	checks: mpsc::Sender<oneshot::Sender<AskerPresence>>,
	gap: Cell<u64>,
}

impl Reader {
	fn watch(&self) -> AskerWatch {
		AskerWatch {
			changes: self.current.subscribe(),
			checks: self.checks.clone(),
		}
	}

	fn publish(&self, value: AskerPresence) {
		self.current.send_if_modified(|current| {
			let changed = *current != value;
			*current = value;
			changed
		});
	}
}

impl Readers {
	pub(super) fn observe(live: &Rc<Live>, conversation: &ConversationId, author: Author) -> AskerWatch {
		let key = (conversation.clone(), author);
		if let Some(reader) = live.presence.0.borrow().get(&key).and_then(Weak::upgrade)
			&& reader.current.receiver_count() != 0
		{
			return reader.watch();
		}
		let (current, changes) = watch::channel(AskerPresence::Unknown);
		let (checks, confirmed) = mpsc::channel(2);
		let reader = Rc::new(Reader {
			current,
			changed: Notify::new(),
			checks: checks.clone(),
			gap: Cell::default(),
		});
		live.presence.0.borrow_mut().insert(key.clone(), Rc::downgrade(&reader));
		let live = Rc::clone(live);
		tokio::task::spawn_local(async move {
			let following = async {
				if let Ok(Some(seat)) = live.view.room_author_presence(key.0.as_str()).await {
					follow(&reader, &seat, author, confirmed).await;
				}
			};
			tokio::select! {
				() = reader.current.closed() => {}
				() = following => reader.publish(AskerPresence::Unknown),
			}
			let mut held = live.presence.0.borrow_mut();
			if held
				.get(&key)
				.is_some_and(|current| current.ptr_eq(&Rc::downgrade(&reader)))
			{
				held.remove(&key);
			}
		});
		AskerWatch { changes, checks }
	}

	pub(super) fn heard(&self, batch: &attached::Batch) {
		let readers = self.0.borrow();
		if readers.is_empty() {
			return;
		}
		for ((room, _), weak) in readers.iter() {
			let Some(reader) = weak.upgrade() else { continue };
			if batch.gap || batch.unavailable {
				reader.gap.set(reader.gap.get().saturating_add(1));
				reader.publish(AskerPresence::Unknown);
			}
			if batch.gap
				|| batch.unavailable
				|| batch.events.iter().any(|event| {
					event.conversation.kind == attached::Kind::Room
						&& event.conversation.id == room.as_str()
						&& match &event.notice {
							attached::Notice::Line(line) => line.presence_changed,
							attached::Notice::Other(kind) => kind == rooms_application::room::author::PRESENCE_CHANGED,
						}
				}) {
				reader.changed.notify_one();
			}
		}
	}
}

async fn follow(
	reader: &Reader,
	seat: &RoomAuthorPresence<HostPlatform>,
	author: Author,
	mut checks: mpsc::Receiver<oneshot::Sender<AskerPresence>>,
) {
	reader.publish(read(reader, seat, author).await);
	loop {
		let checking = tokio::select! {
			biased;
			check = checks.recv() => check,
			() = reader.changed.notified() => None,
		};
		let state = read(reader, seat, author).await;
		reader.publish(state);
		if let Some(checking) = checking {
			let _ = checking.send(state);
		}
	}
}

async fn read(reader: &Reader, seat: &RoomAuthorPresence<HostPlatform>, author: Author) -> AskerPresence {
	let gap = reader.gap.get();
	let state = seat.get(author).await.unwrap_or(AskerPresence::Unknown);
	if reader.gap.get() == gap {
		state
	} else {
		AskerPresence::Unknown
	}
}
