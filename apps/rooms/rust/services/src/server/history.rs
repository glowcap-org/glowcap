//! Retention belongs to the portable index. This host owner restores the
//! history directory and serializes the admitted effects, with one bounded queue.
//! A failed persistence effect ends the server: later effects cannot safely
//! continue from storage whose outcome no longer matches the live index.
use super::error::Error;
use rooms_application::server::{
	history::{Persist, file_name},
	rooms::RoomKey,
};
use tokio::sync::{mpsc, oneshot};
mod file;
pub(super) use file::{Backend, open};

/// Queued tails share immutable rows with the live index. At most one new
/// retained row is introduced per admitted mutation, plus at most `LINES_KEPT` shared
/// row references per queued replacement. The in-flight write adds one slot.
pub(super) const QUEUE: usize = 1024;

/// A slot in the history writer's queue, taken before any effect commits.
/// `None` when this server keeps no history.
pub(super) type Reserved = Option<mpsc::OwnedPermit<Job>>;

pub(super) enum Job {
	Persist(Persist),
	Erase { room: String, done: oneshot::Sender<()> },
}

/// Reserve before touching policy, then transfer the effect without another
/// fallible step. Ordinary room effects cannot carry persistence by type.
pub(super) fn mutate<T>(
	state: &mut super::state::State,
	change: impl FnOnce(
		&mut rooms_application::server::rooms::Rooms<u64, glowcap::Ref>,
	) -> Result<
		(T, rooms_application::server::rooms::Mutation<u64, glowcap::Ref>),
		rooms_application::server::rooms::Refusal,
	>,
) -> Result<T, String> {
	let reserved = reserve(state)?;
	let (result, mutation) = change(&mut state.rooms).map_err(|refusal| refusal.reason())?;
	if let (Some(reserved), Some(persist)) = (reserved, mutation.persist) {
		reserved.send(Job::Persist(persist));
	}
	state.apply_rooms(mutation.effects);
	Ok(result)
}

/// Take a slot in the history writer's queue. A full queue answers busy and
/// an ended writer refuses, both before anything changed.
pub(super) fn reserve(state: &super::state::State) -> Result<Reserved, String> {
	if state.rooms.keeps_history() {
		reserve_worker(state)
	} else {
		Ok(None)
	}
}

pub(super) fn reserve_worker(state: &super::state::State) -> Result<Reserved, String> {
	state
		.history
		.as_ref()
		.map(|history| {
			history.clone().try_reserve_owned().map_err(|error| match error {
				mpsc::error::TrySendError::Full(_) => super::answer::busy("history writer").reason(),
				mpsc::error::TrySendError::Closed(_) => "the history writer has ended".into(),
			})
		})
		.transpose()
}

/// Whether `directory` holds a kept file for `room`, found from its key alone.
/// Only Forget asks, while retention is off and no index holds the room.
pub(super) fn kept_file(directory: &std::path::Path, room: &RoomKey) -> Result<bool, String> {
	let path = directory.join(file_name(room.as_str()));
	match std::fs::symlink_metadata(&path) {
		Ok(_) => Ok(true),
		Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(false),
		Err(error) => Err(format!("cannot read room history file {}: {error}", path.display())),
	}
}

/// The room authority writer supplies the slot and holds the room closed
/// while this erase runs behind every earlier history job.
pub(super) async fn erase(reserved: Reserved, room: String) -> Result<(), String> {
	if let Some(reserved) = reserved {
		let (done, finished) = oneshot::channel();
		reserved.send(Job::Erase { room, done });
		finished
			.await
			.map_err(|_| "the room history erase requires restart to finish".to_owned())?;
	}
	Ok(())
}

pub(super) async fn worker(mut backend: Backend, mut changes: mpsc::Receiver<Job>) -> Result<(), Error> {
	while let Some(change) = changes.recv().await {
		let (held, outcome) = tokio::task::spawn_blocking(move || {
			let outcome = match change {
				Job::Persist(change) => backend.persist(change),
				Job::Erase { room, done } => backend
					.erase(&room)
					.map_err(|cause| ("erase a room's history", cause))
					.map(|()| {
						// tolerant: the erase is done; a caller that stopped waiting
						// never learns that it finished.
						let _ = done.send(());
					}),
			};
			(backend, outcome)
		})
		.await
		.map_err(|e| Error::Worker(e.to_string()))?;
		outcome.map_err(|(what, cause)| Error::History(format!("could not {what}: {cause}")))?;
		backend = held;
	}
	Ok(())
}
