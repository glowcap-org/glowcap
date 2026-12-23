//! Attachments in. Before a turn starts, the files its trigger lines carry are
//! saved into the conversation's managed directory, so the harness reads
//! them as ordinary files. They land in `inbox/<turn>/<n>-<name>` and the
//! prompt lists each saved path, or why a file was not saved. A file that
//! cannot be saved never fails the turn.
//!
//! Each attempt of a turn starts from an empty inbox, so nothing the harness
//! left there on an earlier attempt passes for a fetched file. The clear
//! waits for the writes of fetches still in flight ([`Store::inbox`]), so a
//! file an earlier run was still saving lands before it and goes with it.
//! When the stop comes during that wait, the turn waits and the next start
//! clears. When the fetches' time limit comes, the attempt ends out of time
//! before the harness sees the inbox. The directory goes after those writes
//! once its turn is done.
use super::{
	classify::Trigger,
	ledger::TurnId,
	rooms::{Attachment, Rooms, RoomsErrorKind},
	store::{self, Store},
};
use rooms_application::files::{MAX_FILE_BYTES, sources};
use rooms_services::session::attached::write_under_way;
use std::{
	cell::Cell,
	path::{Path, PathBuf},
	pin::{Pin, pin},
};
use tokio::time::{Instant, sleep_until};

/// Why a file was not saved when the share of the reply's deadline that
/// fetches may spend has passed.
const OUT_OF_TIME: &str = "fetching the message's files used up the time they may take of the reply's deadline";

/// Why a file was not saved when the fetches' stop came first.
const STOPPED: &str = "the fetch was stopped before this file was saved";

/// Why a file is not saved when a saved name already holds the highest index.
const NO_INDEX_LEFT: &str = "the turn's inbox holds a file at the highest index, which leaves no number for this one";

/// The most bytes one saved file may hold. It is the most one file carries.
pub const FILE_CAP: usize = MAX_FILE_BYTES;
/// The most bytes one turn saves in all, the most the receiving budget holds.
pub const TURN_CAP: usize = sources::MAX_BYTES;
/// The longest a saved name is, after its index.
const NAME_BYTES: usize = 64;
const DIRECTORY: &str = "inbox";

/// What became of one attachment.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Fetched {
	/// The saved path shown to the agent.
	Saved(String),
	/// Not saved, for this reason.
	Skipped(String),
}

/// A name a member chose, as a safe single path component: ASCII letters,
/// digits, dot, dash and underscore, no leading dot, bounded in length.
fn sanitize(name: &str) -> String {
	let cleaned: String = name
		.chars()
		.map(|c| {
			if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') {
				c
			} else {
				'_'
			}
		})
		.collect();
	let trimmed = cleaned.trim_start_matches('.');
	let bounded = trimmed.get(..NAME_BYTES.min(trimmed.len())).unwrap_or_default();
	if bounded.is_empty() {
		"file".into()
	} else {
		bounded.into()
	}
}

fn turn_dir(turn: TurnId) -> PathBuf {
	Path::new(DIRECTORY).join(turn.0.to_string())
}

/// The managed attachment directory a shared-workdir agent can read.
pub fn path(workdir: &Path) -> PathBuf {
	workdir.join(DIRECTORY)
}

/// The inboxes an agent working outside its conversation's managed directory
/// reads the turn's attachments from.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Reach {
	/// One conversation's inbox directory.
	One(PathBuf),
	/// Every conversation's inbox under the bot's work directory, which this
	/// names, for a session that serves every conversation.
	Every(PathBuf),
}

impl Reach {
	/// The path every file the reach holds lies under: the one inbox, or
	/// each conversation's inbox with `*` in place of its directory under the
	/// work directory.
	pub fn pattern(&self) -> PathBuf {
		match self {
			Reach::One(inbox) => inbox.clone(),
			Reach::Every(work) => work.join("*").join(DIRECTORY),
		}
	}
}

/// The inboxes a turn's agent reads, for a bot whose store is at `root`: a
/// session `shared` by every conversation reads each one, and an agent that
/// works in `workdir` outside its conversation's `managed` directory reads
/// that conversation's. An agent that works in its managed directory reads
/// its inbox there, so it needs none.
pub fn reach(root: &Path, shared: bool, workdir: &Path, managed: &Path) -> Option<Reach> {
	if shared {
		Some(Reach::Every(store::work_root(root)))
	} else {
		(workdir != managed).then(|| Reach::One(path(managed)))
	}
}

/// Name fetched files from an agent working outside the managed directory.
pub fn use_absolute_paths(workdir: &Path, files: &mut [Fetched]) {
	for file in files {
		if let Fetched::Saved(path) = file {
			*path = workdir.join(&*path).display().to_string();
		}
	}
}

fn refused(at: &Path) -> String {
	format!(
		"{} is not a directory of its own, so nothing is saved or removed there",
		at.display()
	)
}

/// The shared `inbox` directory of `workdir`, or none when there is none.
/// The harness writes in its working directory, so a link or a file it left
/// in the inbox's place is refused: saving or removing through it would
/// reach wherever it points.
fn own_inbox(workdir: &Path) -> Result<Option<PathBuf>, String> {
	let shared = workdir.join(DIRECTORY);
	match std::fs::symlink_metadata(&shared) {
		Ok(metadata) if metadata.is_dir() => Ok(Some(shared)),
		Ok(_) => Err(refused(&shared)),
		Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
		Err(error) => Err(format!("the inbox directory could not be read: {error}")),
	}
}

/// Make the directory `at` unless something is there already, which the
/// caller looks at.
fn made(at: &Path) -> Result<(), String> {
	match std::fs::create_dir(at) {
		Err(error) if error.kind() != std::io::ErrorKind::AlreadyExists => {
			Err(format!("the inbox directory could not be made: {error}"))
		}
		_ => Ok(()),
	}
}

/// Make an empty inbox for `turn` under `workdir`. Whatever stands at the
/// turn's path is removed first, a link as itself and never what it points
/// to. The shared `inbox` directory must be a directory of its own
/// ([`own_inbox`]), and the turn's directory must be new, so a file the
/// harness left there cannot pass for a fetched one. No harness of this
/// conversation runs while its files are fetched.
fn fresh_inbox(workdir: &Path, turn: TurnId) -> Result<(), String> {
	let shared = workdir.join(DIRECTORY);
	made(&shared)?;
	let own = own_inbox(workdir)?
		.ok_or_else(|| refused(&shared))?
		.join(turn.0.to_string());
	let cleared = match std::fs::symlink_metadata(&own) {
		Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
		Err(error) => Err(error),
		Ok(metadata) if metadata.is_dir() => std::fs::remove_dir_all(&own),
		Ok(_) => std::fs::remove_file(&own),
	};
	cleared.map_err(|error| format!("the last attempt's inbox could not be cleared: {error}"))?;
	std::fs::create_dir(&own).map_err(|error| match error.kind() {
		std::io::ErrorKind::AlreadyExists => refused(&own),
		_ => format!("the inbox directory could not be made: {error}"),
	})
}

/// When a run's fetches must end: halfway through what is left of the
/// reply's deadline `ends`, so the agent keeps at least the other half.
pub fn fetch_ends(ends: Instant) -> Instant {
	let now = Instant::now();
	now + ends.saturating_duration_since(now) / 2
}

/// Where a fetch saves: how far the turn's inbox is already filled.
#[derive(Clone, Copy)]
pub struct Filled {
	/// The highest index a saved name in the turn's inbox holds, so a new
	/// name's index goes on after it.
	last: usize,
	/// The bytes the saved files hold.
	bytes: usize,
}

impl Filled {
	/// Where `file` goes in the inbox of `turn`, relative to the working
	/// directory, or why it is not saved. A file past a limit takes its number
	/// all the same.
	pub fn next(&mut self, turn: TurnId, file: &Attachment) -> Result<PathBuf, String> {
		// A saved name may hold the highest index, which leaves no number.
		self.last = self.last.checked_add(1).ok_or(NO_INDEX_LEFT)?;
		if file.size > FILE_CAP {
			return Err(format!("it is larger than the {FILE_CAP} byte limit"));
		}
		if self.bytes.saturating_add(file.size) > TURN_CAP {
			return Err(format!("the turn's files together pass the {TURN_CAP} byte limit"));
		}
		Ok(turn_dir(turn).join(saved_name(self.last, &file.name)))
	}

	/// Where `file` goes when its place `taken` was filled while its bytes
	/// arrived, as the serving bot and the turn's commands save beside each
	/// other. None when the inbox as it stands now gives the same place, so
	/// what fills it is no saved file and no later look moves past it.
	pub fn past(
		&mut self,
		workdir: &Path,
		turn: TurnId,
		file: &Attachment,
		taken: &Path,
	) -> Result<Option<PathBuf>, String> {
		*self = kept_inbox(workdir, turn)?;
		let next = self.next(turn, file)?;
		Ok((next != taken).then_some(next))
	}
}

/// The name the file `number`, which a member named `name`, is saved as:
/// `<n>-<name>`, which [`saved_index`] reads back.
fn saved_name(number: usize, name: &str) -> String {
	format!("{number}-{}", sanitize(name))
}

/// The index a name the bot gave starts with, `<n>-<name>` ([`saved_name`]),
/// or none for any other name.
fn saved_index(name: &std::ffi::OsStr) -> Option<usize> {
	let (index, rest) = name.to_str()?.split_once('-')?;
	if rest.is_empty() || !index.bytes().all(|byte| byte.is_ascii_digit()) {
		return None;
	}
	index.parse().ok()
}

/// Save the attachments of `triggers`, one outcome per file in trigger order,
/// into the turn's inbox, cleared first. The Rooms implementation bounds each
/// fetch by its own deadline, and every fetch together ends by `ends` or
/// `stop`, whichever comes first: the file under way then fails at its next
/// read and leaves nothing, and the files after it are skipped. When one of
/// them comes while the clear waits for writes in flight, nothing is cleared
/// or saved and there are no outcomes: the inbox holds what this attempt did
/// not save.
pub async fn fetch<R: Rooms>(
	(rooms, store): (&R, &Store),
	workdir: &Path,
	turn: TurnId,
	triggers: &[Trigger],
	ends: Instant,
	stop: impl Future<Output = ()>,
) -> Option<Vec<Vec<Fetched>>> {
	let lock = store.inbox(turn);
	let mut stop = pin!(stop);
	let clearing = until_ended(lock.write(), stop.as_mut(), ends).await.ok()?;
	let inbox = triggers
		.iter()
		.any(|trigger| !trigger.files.is_empty())
		.then(|| fresh_inbox(workdir, turn));
	// Held from the clear on, so no other clear comes between it and these
	// saves.
	let _saving = clearing.downgrade();
	let filled = (Filled { last: 0, bytes: 0 }, ends);
	Some(save((rooms, store), (workdir, turn), triggers, inbox, filled, stop).await)
}

/// Save the attachments of `triggers` after the highest index the turn's
/// inbox already holds, which stays: the turn's harness may be reading it. The
/// turn's directory is made when it is not there, and a file the harness
/// left at its path is refused, as [`fresh_inbox`] refuses it. `ends` and
/// `stop` end the fetches as for [`fetch`], and a stop already come makes
/// nothing, not even the directory its turn's removal took.
pub async fn fetch_more<R: Rooms>(
	(rooms, store): (&R, &Store),
	workdir: &Path,
	turn: TurnId,
	triggers: &[Trigger],
	ends: Instant,
	stop: impl Future<Output = ()>,
) -> Vec<Vec<Fetched>> {
	let lock = store.inbox(turn);
	let mut stop = pin!(stop);
	let _saving = match until_ended(lock.read(), stop.as_mut(), ends).await {
		Ok(saving) => saving,
		Err(why) => return ended_first((rooms, store), (workdir, turn), triggers, why, ends).await,
	};
	let inbox = triggers
		.iter()
		.any(|trigger| !trigger.files.is_empty())
		.then(|| kept_inbox(workdir, turn));
	let filled = match &inbox {
		Some(Ok(filled)) => *filled,
		_ => Filled { last: 0, bytes: 0 },
	};
	let inbox = inbox.map(|made| made.map(|_| ()));
	save((rooms, store), (workdir, turn), triggers, inbox, (filled, ends), stop).await
}

/// `locking` once it holds the inbox, unless `stop` or `ends` comes first,
/// looked at in that order: then why, as a file not started is told.
async fn until_ended<G>(
	locking: impl Future<Output = G>,
	stop: Pin<&mut impl Future<Output = ()>>,
	ends: Instant,
) -> Result<G, &'static str> {
	tokio::select! {
		biased;
		() = stop => Err(STOPPED),
		() = sleep_until(ends) => Err(OUT_OF_TIME),
		held = locking => Ok(held),
	}
}

/// What [`save`] tells of `triggers` when `why` ended their fetches before
/// any began: each file's own limit, and otherwise `why`.
async fn ended_first<R: Rooms>(
	at: (&R, &Store),
	place: (&Path, TurnId),
	triggers: &[Trigger],
	why: &str,
	ends: Instant,
) -> Vec<Vec<Fetched>> {
	let unmade = Some(Err(why.to_owned()));
	let empty = Filled { last: 0, bytes: 0 };
	save(at, place, triggers, unmade, (empty, ends), std::future::pending()).await
}

/// The turn's inbox as it stands, made when it is not there, and how full it
/// is.
pub fn kept_inbox(workdir: &Path, turn: TurnId) -> Result<Filled, String> {
	let shared = workdir.join(DIRECTORY);
	made(&shared)?;
	let own = own_inbox(workdir)?
		.ok_or_else(|| refused(&shared))?
		.join(turn.0.to_string());
	// Made before it is looked at, so two writers that both find none share it.
	made(&own)?;
	match std::fs::symlink_metadata(&own) {
		Ok(metadata) if metadata.is_dir() => {}
		Ok(_) => return Err(refused(&own)),
		Err(error) => return Err(format!("the inbox directory could not be read: {error}")),
	}
	let unread = |error: std::io::Error| format!("the inbox directory could not be read: {error}");
	let mut filled = Filled { last: 0, bytes: 0 };
	let held = std::fs::read_dir(&own).map_err(unread)?;
	// What the harness wrote here is its own, and takes no index or share.
	for entry in held {
		let entry = entry.map_err(unread)?;
		if !entry.file_type().map_err(unread)?.is_file() {
			continue;
		}
		let Some(index) = saved_index(&entry.file_name()) else {
			continue;
		};
		let size = entry.metadata().map_err(unread)?.len();
		filled.last = filled.last.max(index);
		filled.bytes = filled.bytes.saturating_add(usize::try_from(size).unwrap_or(usize::MAX));
	}
	Ok(filled)
}

async fn save<R: Rooms>(
	(rooms, store): (&R, &Store),
	(workdir, turn): (&Path, TurnId),
	triggers: &[Trigger],
	inbox: Option<Result<(), String>>,
	(mut filled, ends): (Filled, Instant),
	stop: impl Future<Output = ()>,
) -> Vec<Vec<Fetched>> {
	// Why the fetches ended, once they have. A fetch observes the end at its
	// next read, so no write is dropped between its steps.
	let ended = Cell::new(None);
	let ending = async {
		let why = tokio::select! {
			biased;
			() = stop => STOPPED,
			() = sleep_until(ends) => OUT_OF_TIME,
		};
		ended.set(Some(why));
	};
	let mut ending = std::pin::pin!(ending);
	let mut outcomes = Vec::new();
	for trigger in triggers {
		let mut row = Vec::new();
		for file in &trigger.files {
			let mut place = match filled.next(turn, file) {
				Ok(place) => place,
				Err(reason) => {
					row.push(Fetched::Skipped(reason));
					continue;
				}
			};
			let made = loop {
				// The end is polled only by a fetch, and never again once it came.
				let fetched = match (&inbox, ended.get()) {
					(Some(Err(reason)), _) => break Err(reason.clone()),
					(_, Some(why)) => break Err(why.to_owned()),
					_ if Instant::now() >= ends => break Err(OUT_OF_TIME.to_owned()),
					_ => rooms.fetch(file, &workdir.join(&place), ending.as_mut()).await,
				};
				let Err(error) = fetched else { break Ok(()) };
				let next = match error.kind {
					RoomsErrorKind::Exists => filled.past(workdir, turn, file, &place),
					_ => Ok(None),
				};
				match next {
					Ok(Some(next)) => place = next,
					Ok(None) => {
						break Err(ended
							.get()
							.map_or_else(|| format!("it could not be fetched: {error}"), str::to_owned));
					}
					Err(reason) => break Err(reason),
				}
			};
			match made {
				Ok(()) => {
					filled.bytes += file.size;
					row.push(Fetched::Saved(place.display().to_string()));
				}
				Err(reason) => {
					store.log(&format!("turn {}: attachment {}: {reason}", turn.0, filled.last));
					row.push(Fetched::Skipped(reason));
				}
			}
		}
		outcomes.push(row);
	}
	outcomes
}

/// Remove what `fetch` saved for `turn` once the writes in flight there
/// settle: they hold the inbox, and [`remove`] waits to hold it alone.
pub async fn remove_after_writes(store: &Store, stem: &str, turn: TurnId) {
	let lock = store.inbox(turn);
	let _removing = lock.write().await;
	remove(store, stem, turn);
}

/// Remove what `fetch` saved for `turn`, inside an inbox of its own
/// ([`own_inbox`]). A directory left behind is only disk the next start
/// sweeps, so a failure is logged and not raised.
fn remove(store: &Store, stem: &str, turn: TurnId) {
	let workdir = store::work_dir(store.root(), stem);
	let path = match own_inbox(&workdir) {
		Ok(Some(shared)) => shared.join(turn.0.to_string()),
		Ok(None) => return,
		// best-effort: nothing is removed through an inbox that is not its
		// own, and the saved files are a copy the next turn's inbox replaces.
		Err(reason) => return store.log(&format!("turn {}: {reason}", turn.0)),
	};
	match std::fs::remove_dir_all(&path) {
		Ok(()) => {}
		Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
		// best-effort: the saved files are a copy, and the sweep at the next
		// start removes the directory again.
		Err(error) => store.log(&format!("removing {}: {error}", path.display())),
	}
}

/// Remove the inbox of every turn that is not open, left by a bot that
/// stopped between finishing a turn and removing its files, and in an open
/// turn's inbox the siblings its cut writes left of names it saves. Only a
/// working directory and an inbox of their own are swept, so a link in
/// either place reaches nothing. What cannot be read or removed is logged
/// and stays.
pub fn sweep(store: &Store, open: &[TurnId]) {
	// best-effort: each failure below leaves only disk, which the next start
	// sweeps again, and the log names it.
	let failed = |what: &Path, error: &dyn std::fmt::Display| {
		store.log(&format!("sweeping inboxes: {}: {error}", what.display()));
	};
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
			let id = turn.file_name().to_str().and_then(|name| name.parse::<u64>().ok());
			if id.is_some_and(|id| open.contains(&TurnId(id))) {
				match turn.file_type() {
					Ok(kind) if kind.is_dir() => remove_cut_writes(&turn.path(), &failed),
					Ok(_) => {}
					Err(error) => failed(&turn.path(), &error),
				}
				continue;
			}
			// A link is removed as itself, never what it points to.
			let removed = match turn.file_type() {
				Ok(kind) if kind.is_dir() => std::fs::remove_dir_all(turn.path()),
				Ok(_) => std::fs::remove_file(turn.path()),
				Err(error) => Err(error),
			};
			if let Err(error) = removed {
				failed(&turn.path(), &error);
			}
		}
	}
}

/// Remove from the open turn's inbox `held` the siblings of writes a stopping
/// bot cut ([`write_under_way`]) that wrap a name the inbox saves
/// ([`saved_name`]), and nothing else: the harness's files stay, whatever
/// their form. A whole file such a write linked but never listed stays: it
/// is a file a member sent to that turn.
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
		let name = entry.file_name();
		let cut = write_under_way(&name).is_some_and(|saved| saved_index(saved.as_ref()).is_some());
		if !cut {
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

#[cfg(test)]
pub(crate) mod tests;
