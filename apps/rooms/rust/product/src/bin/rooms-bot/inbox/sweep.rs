//! What a start removes: the inboxes a stopped bot left behind, and their
//! lock files.
use super::{Store, TurnId, UNREAD, is_part, lock, own_inbox, store, unsettled};
use rooms_services::session::control::Failure;
use std::{fs::DirEntry, path::Path};

/// Remove the inbox of every turn that is not open, left by a bot that
/// stopped between finishing a turn and removing its files, and in an open
/// turn's inbox the siblings its cut writes left of names it saves. Only a
/// working directory and an inbox of their own are swept, so a link in
/// either place reaches nothing. The lock files that killed holders
/// left go too. What cannot be read or removed is logged and stays.
pub fn sweep(store: &Store, open: &[TurnId]) {
	// best-effort: each failure below leaves only disk, which the next start
	// sweeps again, and the log names it.
	let failed = |what: &Path, error: &dyn std::fmt::Display| {
		store.log(&format!("sweeping inboxes: {}: {error}", what.display()));
	};
	sweep_inboxes(store, open, &failed);
	lock::sweep(store.root(), &failed);
}

/// Sweep the inboxes under every conversation's working directory.
fn sweep_inboxes(store: &Store, open: &[TurnId], failed: &impl Fn(&Path, &dyn std::fmt::Display)) {
	let root = store::work_root(store.root());
	let conversations = match std::fs::read_dir(&root) {
		Ok(conversations) => conversations,
		Err(error) if error.kind() == std::io::ErrorKind::NotFound => return,
		Err(error) => return failed(&root, &error),
	};
	for conversation in conversations {
		let conversation = match conversation {
			Ok(conversation) => conversation,
			Err(error) => {
				failed(&root, &error);
				continue;
			}
		};
		let workdir = conversation.path();
		match conversation.file_type() {
			Ok(kind) if kind.is_dir() => {}
			Ok(_) => continue,
			Err(error) => {
				failed(&workdir, &error);
				continue;
			}
		}
		let shared = match own_inbox(&workdir) {
			Ok(Some(shared)) => shared,
			Ok(None) => continue,
			Err(reason) => {
				failed(&workdir, &reason);
				continue;
			}
		};
		let turns = match std::fs::read_dir(&shared) {
			Ok(turns) => turns,
			Err(error) => {
				failed(&shared, &error);
				continue;
			}
		};
		for turn in turns {
			let turn = match turn {
				Ok(turn) => turn,
				Err(error) => {
					failed(&shared, &error);
					continue;
				}
			};
			let stem = conversation.file_name();
			if let Err(reason) = sweep_turn(store, &stem.to_string_lossy(), &turn, open, failed) {
				failed(&turn.path(), &reason);
			}
		}
	}
}

/// Sweep what stands at `turn` in the inbox of the conversation of `stem`.
/// Where a command of the turn that outlived the last bot still saves, an open
/// turn's next clear waits for it, and so does the removal this asks for when
/// the turn is over.
fn sweep_turn(
	store: &Store,
	stem: &str,
	turn: &DirEntry,
	open: &[TurnId],
	failed: &impl Fn(&Path, &dyn std::fmt::Display),
) -> Result<(), Failure> {
	let id = lock::turn_named(&turn.file_name());
	let is_open = id.is_some_and(|id| open.contains(&id));
	let held = id.map(|id| lock::try_hold(store.root(), id)).transpose()?;
	if let (Some(id), Some(None)) = (id, &held) {
		if !is_open {
			store.remove_inbox(stem, id);
		}
		return Ok(());
	}
	let is_dir = turn.file_type().map_err(unsettled(UNREAD))?.is_dir();
	if is_open {
		if is_dir {
			remove_cut_writes(&turn.path(), failed);
		}
		return Ok(());
	}
	// A link is removed as itself, never what it points to.
	if is_dir {
		std::fs::remove_dir_all(turn.path())
	} else {
		std::fs::remove_file(turn.path())
	}
	.map_err(unsettled("it could not be removed"))
}

/// Remove from the open turn's inbox `held` the siblings of writes a stopping
/// bot cut ([`is_part`]), and nothing else. A whole file such a write linked
/// but never listed stays: it is a file a member sent to that turn.
/// The turn's next attempt clears its inbox, and this covers an inbox that
/// cannot be cleared, as when the harness left a read-only directory in it:
/// that attempt still runs its agent.
fn remove_cut_writes(held: &Path, failed: &impl Fn(&Path, &dyn std::fmt::Display)) {
	let entries = match std::fs::read_dir(held) {
		Ok(entries) => entries,
		Err(error) => return failed(held, &error),
	};
	for entry in entries {
		let entry = match entry {
			Ok(entry) => entry,
			Err(error) => {
				failed(held, &error);
				continue;
			}
		};
		if !is_part(&entry.file_name()) {
			continue;
		}
		let removed = match entry.file_type() {
			Ok(kind) if kind.is_file() => std::fs::remove_file(entry.path()),
			Ok(_) => continue,
			Err(error) => Err(error),
		};
		if let Err(error) = removed {
			failed(&entry.path(), &error);
		}
	}
}
