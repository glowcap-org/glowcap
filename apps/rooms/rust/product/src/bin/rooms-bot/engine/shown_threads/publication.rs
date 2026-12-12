//! One advertised room watch per hosted thread object. Its lifetime comes
//! from its exact share, while the private key keeps the logical thread word.
use super::{ConversationId, Env, HOSTING_DEADLINE, Handle, Rooms, Thread, within};
use crate::bot::rooms::RoomWatch;
use std::rc::Rc;
use tokio::sync::Mutex;

pub(super) type Watch = Rc<Mutex<Option<RoomWatch>>>;

/// Publish this object's watch once a turn has posted through the open
/// thread. Serialize the watch's first registration with concurrent retries.
/// Reseating reuses its share and link with a fresh private observation.
pub(in crate::bot::engine) async fn publish<R: Rooms>(env: &Env<'_, R>, handle: Handle, conversation: &ConversationId) {
	let Some(key) = env.thread_words().publication(conversation) else {
		return;
	};
	let watch = env.shown_threads.held.borrow_mut().iter_mut().find_map(|one| {
		(one.handle == handle && one.thread.word().is_some())
			.then(|| one.publication.get_or_insert_with(Default::default).clone())
	});
	let Some(watch) = watch else { return };
	let mut publication = watch.lock().await;
	if publication.is_none() {
		let detail = super::super::feed::shown(env.config);
		let shared = within(HOSTING_DEADLINE, env.rooms.share::<Thread>(handle, &detail, None)).await;
		match shared {
			Ok(shared) => *publication = Some(RoomWatch::new(shared)),
			Err(error) => {
				env.store.log(&format!(
					"the agent session could not make a watch link: {}",
					error.message
				));
				return;
			}
		}
	}
	if let Some(watch) = &mut *publication {
		let published = env.rooms.publish_thread(handle, conversation, &key, watch);
		match within(HOSTING_DEADLINE, published).await {
			Ok(()) => {
				let mut held = env.shown_threads.held.borrow_mut();
				if let Some(one) = held.iter_mut().find(|one| one.handle == handle) {
					one.advertised_link.get_or_insert_with(|| watch.shared.link.clone());
				}
			}
			Err(error) => env.store.log(&format!(
				"the room could not publish its agent session: {}",
				error.message
			)),
		}
	}
}
