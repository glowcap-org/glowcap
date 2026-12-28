//! Attachments in. Before a turn starts, the files its trigger lines carry are
//! saved into the conversation's managed directory, so the harness reads
//! them as ordinary files. They land in `inbox/<turn>/<n>-<name>` and the
//! prompt lists each saved path, or why a file was not saved. A file that
//! cannot be saved never fails the turn. The turn's `fetch` command saves
//! files of earlier lines beside them, from a process of its own.
//!
//! Every writer holds the turn's inbox ([`hold`]) from its look at what the
//! inbox holds until its files are saved, across processes and across the
//! wait for each file's bytes. So fetches into one inbox run one at a time,
//! each file has a number of its own, and the byte limit counts every file.
//!
//! Each attempt of a turn starts from an empty inbox, so nothing the harness
//! left there on an earlier attempt passes for a fetched file. The clear
//! holds the inbox too, so a file still being saved lands before it and goes
//! with it. When the bot itself stops during that wait, the turn stays open and
//! its attempt after the next start clears. A member's stop during it ends the
//! turn. When the fetches' time limit comes during it, the attempt ends before
//! the harness sees the inbox. Once the turn is done, its removal waits for
//! the write under way. A `fetch` command that gets the inbox after that finds
//! its turn ended and makes nothing.
use super::{
	classify::Trigger,
	error::Error,
	ledger::TurnId,
	rooms::{Attachment, Cursor, Rooms},
	store::{self, Store},
};
use rooms_application::{
	failure::Retry,
	files::{MAX_FILE_BYTES, sources},
};
use rooms_services::session::{attached::write_under_way, control::Failure};
use std::{
	cell::{Cell, RefCell},
	collections::HashMap,
	path::{Path, PathBuf},
	pin::pin,
	rc::Rc,
};
use tokio::time::{Instant, sleep_until};

mod lock;
mod sweep;
pub use lock::{Held, hold, outwaited};
pub use sweep::sweep;

/// Why a file was not saved when the time its fetches may take has passed.
/// A fetch that follows its file's arrival has no such time.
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

/// What became of the files of each line a turn holds, by the event that names
/// the line. One attempt's runs share it, because they share its inbox.
#[derive(Clone, Debug, Default)]
pub struct Outcomes(Rc<RefCell<HashMap<Cursor, Vec<Fetched>>>>);

impl Outcomes {
	/// Those of `lines`, whose files `fetched` holds in the same order.
	pub fn of(lines: &[Trigger], fetched: Vec<Vec<Fetched>>) -> Self {
		let events = lines.iter().map(|line| line.event.clone());
		Self(Rc::new(RefCell::new(events.zip(fetched).collect())))
	}

	pub fn record(&self, line: &Trigger, files: Vec<Fetched>) {
		self.0.borrow_mut().insert(line.event.clone(), files);
	}

	/// What became of each file of `lines`. Each line is recorded as its turn
	/// takes it, so one with no record, or with no outcome for each of its
	/// files, is a break in the bot's own state.
	pub fn listed(&self, lines: &[Trigger]) -> Result<Vec<Vec<Fetched>>, Error> {
		let recorded = self.0.borrow();
		let listed = lines.iter().map(|line| match recorded.get(&line.event) {
			Some(files) if files.len() == line.files.len() => Ok(files.clone()),
			_ => Err(Error::state(
				"the record of a turn's files",
				format!(
					"line {:?} is not recorded with an outcome for each of its files",
					line.line
				),
			)),
		});
		listed.collect()
	}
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

/// A refusal that stands until the inbox changes.
fn refused(why: impl ToString) -> Failure {
	Failure::new("refused", Retry::AfterStateChange, why)
}

/// A file step on the inbox that failed, told as `what` it was for.
fn unsettled(what: &'static str) -> impl Fn(std::io::Error) -> Failure {
	move |error| {
		let told = format!("{what}: {error}");
		Failure::from(error).explained(told)
	}
}

const UNMADE: &str = "the inbox directory could not be made";
const UNREAD: &str = "the inbox directory could not be read";

fn not_its_own(at: &Path) -> Failure {
	refused(format!(
		"{} is not a directory of its own, so nothing is saved or removed there",
		at.display()
	))
}

/// The shared `inbox` directory of `workdir`, or none when there is none.
/// The harness writes in its working directory, so a link or a file it left
/// in the inbox's place is refused: saving or removing through it would
/// reach wherever it points.
fn own_inbox(workdir: &Path) -> Result<Option<PathBuf>, Failure> {
	let shared = path(workdir);
	match std::fs::symlink_metadata(&shared) {
		Ok(metadata) if metadata.is_dir() => Ok(Some(shared)),
		Ok(_) => Err(not_its_own(&shared)),
		Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
		Err(error) => Err(unsettled(UNREAD)(error)),
	}
}

/// Make the directory `at` unless something is there already, which the
/// caller looks at.
fn made(at: &Path) -> Result<(), Failure> {
	match std::fs::create_dir(at) {
		Err(error) if error.kind() != std::io::ErrorKind::AlreadyExists => Err(unsettled(UNMADE)(error)),
		_ => Ok(()),
	}
}

/// Where the inbox of `turn` goes under `workdir`, in the shared `inbox`
/// directory, which this makes and which must be a directory of its own
/// ([`own_inbox`]).
fn turn_inbox(workdir: &Path, turn: TurnId) -> Result<PathBuf, Failure> {
	let shared = path(workdir);
	made(&shared)?;
	let shared = own_inbox(workdir)?.ok_or_else(|| not_its_own(&shared))?;
	Ok(shared.join(turn.0.to_string()))
}

/// Remove whatever stands in the place of the inbox of `turn`, a link as
/// itself and never what it points to, for a caller that holds the inbox.
fn clear(workdir: &Path, turn: TurnId) -> Result<(), Failure> {
	let Some(shared) = own_inbox(workdir)? else {
		return Ok(());
	};
	let own = shared.join(turn.0.to_string());
	match std::fs::symlink_metadata(&own) {
		Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
		Err(error) => Err(error),
		Ok(metadata) if metadata.is_dir() => std::fs::remove_dir_all(&own),
		Ok(_) => std::fs::remove_file(&own),
	}
	.map_err(unsettled("the turn's inbox could not be cleared"))
}

/// Make an empty inbox for `turn` under `workdir`, for a caller that holds
/// it. Whatever stands there is removed first, and the directory must be new,
/// so a file the harness left there cannot pass for a fetched one. No harness
/// of this conversation runs while its files are fetched.
fn fresh_inbox(workdir: &Path, turn: TurnId) -> Result<Filled, Failure> {
	let own = turn_inbox(workdir, turn)?;
	clear(workdir, turn)?;
	std::fs::create_dir(&own).map_err(|error| match error.kind() {
		std::io::ErrorKind::AlreadyExists => not_its_own(&own),
		_ => unsettled(UNMADE)(error),
	})?;
	Ok(Filled::default())
}

/// When a run's fetches must end: halfway through what is left of the
/// reply's deadline `ends`, so the agent keeps at least the other half.
pub fn fetch_ends(ends: Instant) -> Instant {
	let now = Instant::now();
	now + ends.saturating_duration_since(now) / 2
}

/// When a turn's fetches end.
#[derive(Clone, Copy)]
pub struct Ends {
	/// When the wait for the turn's inbox ends.
	hold: Instant,
	/// When the saves end, or none for saves that go on while their files
	/// arrive and end by the fetch's own limits and the caller's stop.
	save: Option<Instant>,
}

impl Ends {
	/// The wait for the inbox ends by `hold`, and each file is saved for as
	/// long as it arrives.
	pub fn following(hold: Instant) -> Self {
		Self { hold, save: None }
	}
}

impl From<Instant> for Ends {
	/// Everything ends by `ends`.
	fn from(ends: Instant) -> Self {
		Self {
			hold: ends,
			save: Some(ends),
		}
	}
}

/// Why a file did not go in the inbox.
pub enum Unsaved<E> {
	/// It passes a limit, so its fetch was not tried.
	Refused(Failure),
	/// Its fetch failed.
	Unfetched(E),
}

/// How far a turn's inbox is filled, for as long as its reader holds the
/// inbox ([`hold`]).
#[derive(Default)]
pub struct Filled {
	/// The highest index a saved name in the turn's inbox holds, so a new
	/// name's index goes on after it.
	last: usize,
	/// The bytes the saved files hold.
	bytes: usize,
}

impl Filled {
	/// Save `file` in the inbox of `turn` under `workdir` with one `fetch` to
	/// the path it is given, and return that path relative to `workdir`. A
	/// file past a limit takes its number all the same.
	pub async fn save<E>(
		&mut self,
		workdir: &Path,
		turn: TurnId,
		file: &Attachment,
		fetch: impl AsyncFnOnce(&Path) -> Result<(), E>,
	) -> Result<PathBuf, Unsaved<E>> {
		let place = self.next(turn, file).map_err(Unsaved::Refused)?;
		fetch(&workdir.join(&place)).await.map_err(Unsaved::Unfetched)?;
		self.bytes += file.size;
		Ok(place)
	}

	/// Where `file` goes, relative to the working directory, or the limit it
	/// passes.
	fn next(&mut self, turn: TurnId, file: &Attachment) -> Result<PathBuf, Failure> {
		// A saved name may hold the highest index, which leaves no number.
		self.last = self.last.checked_add(1).ok_or_else(|| refused(NO_INDEX_LEFT))?;
		if file.size > FILE_CAP {
			return Err(refused(format!("it is larger than the {FILE_CAP} byte limit")));
		}
		if self.bytes.saturating_add(file.size) > TURN_CAP {
			return Err(refused(format!(
				"the turn's files together pass the {TURN_CAP} byte limit"
			)));
		}
		Ok(turn_dir(turn).join(saved_name(self.last, &file.name)))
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

/// Whether `name` is the sibling of a write under way ([`write_under_way`])
/// that wraps a name the inbox saves ([`saved_name`]). The harness's own files
/// are not, whatever their form.
fn is_part(name: &std::ffi::OsStr) -> bool {
	write_under_way(name).is_some_and(|saved| saved_index(saved.as_ref()).is_some())
}

/// Save the attachments of `triggers`, one outcome per file in trigger order,
/// into the turn's inbox, cleared first. The Rooms implementation ends a
/// fetch whose sender falls silent, and every fetch together ends by `ends` or
/// `stop`, whichever comes first: the file under way then fails at its next
/// read and leaves nothing, and the files after it are skipped. When one of
/// them comes while the clear waits for the inbox, nothing is cleared or
/// saved and there are no outcomes: the inbox holds what this attempt did
/// not save.
pub async fn fetch<R: Rooms>(
	(rooms, store): (&R, &Store),
	workdir: &Path,
	turn: TurnId,
	triggers: &[Trigger],
	ends: impl Into<Ends>,
	stop: impl Future<Output = ()>,
) -> Option<Vec<Vec<Fetched>>> {
	let ends = ends.into();
	let mut stop = pin!(stop);
	// Held until the files are saved, so no other writer comes between the
	// clear and them.
	let held = tokio::select! {
		biased;
		() = stop.as_mut() => return None,
		held = hold(store.root(), turn, sleep_until(ends.hold)) => held,
	};
	let filed = triggers.iter().any(|trigger| !trigger.files.is_empty());
	let filled = match &held {
		Ok(None) => return None,
		Ok(Some(_)) if filed => fresh_inbox(workdir, turn),
		Ok(Some(_)) => clear(workdir, turn).map(|()| Filled::default()),
		Err(reason) => Err(reason.clone()),
	};
	if !filed && let Err(reason) = &filled {
		// tolerant: this attempt has no file to list beside what stays, and
		// no file's own row to log the reason with.
		store.log(&format!("turn {}: {reason}", turn.0));
	}
	Some(save((rooms, store), (workdir, turn), triggers, (filled, ends.save), stop).await)
}

/// Save the attachments of `triggers` after the highest index the turn's
/// inbox already holds, which stays: the turn's harness may be reading it. The
/// turn's directory is made when it is not there, and a file the harness
/// left at its path is refused. `ends` and `stop` end the fetches as for
/// [`fetch`], and a stop already come makes nothing, not even the directory
/// its turn's removal took.
pub async fn fetch_more<R: Rooms>(
	(rooms, store): (&R, &Store),
	workdir: &Path,
	turn: TurnId,
	triggers: &[Trigger],
	ends: Instant,
	stop: impl Future<Output = ()>,
) -> Vec<Vec<Fetched>> {
	let mut stop = pin!(stop);
	// Held until the files are saved.
	let held = tokio::select! {
		biased;
		() = stop.as_mut() => Err(refused(STOPPED)),
		held = hold(store.root(), turn, sleep_until(ends)) => held.and_then(|held| held.ok_or_else(outwaited)),
	};
	let filled = match &held {
		Ok(_) => kept_inbox(workdir, turn),
		Err(reason) => Err(reason.clone()),
	};
	save((rooms, store), (workdir, turn), triggers, (filled, Some(ends)), stop).await
}

/// The turn's inbox as it stands, made when it is not there, and how full it
/// is, for a caller that holds it. Nothing else saves there meanwhile, so the
/// sibling of a write is one that was cut, and it is removed.
pub fn kept_inbox(workdir: &Path, turn: TurnId) -> Result<Filled, Failure> {
	let own = turn_inbox(workdir, turn)?;
	made(&own)?;
	let unread = unsettled(UNREAD);
	if !std::fs::symlink_metadata(&own).map_err(&unread)?.is_dir() {
		return Err(not_its_own(&own));
	}
	let mut filled = Filled::default();
	// What the harness wrote here is its own, and takes no index or share.
	for entry in std::fs::read_dir(&own).map_err(&unread)? {
		let entry = entry.map_err(&unread)?;
		if !entry.file_type().map_err(&unread)?.is_file() {
			continue;
		}
		if is_part(&entry.file_name()) {
			std::fs::remove_file(entry.path()).map_err(unsettled("a cut write could not be removed"))?;
			continue;
		}
		let Some(index) = saved_index(&entry.file_name()) else {
			continue;
		};
		let size = entry.metadata().map_err(&unread)?.len();
		filled.last = filled.last.max(index);
		filled.bytes = filled.bytes.saturating_add(usize::try_from(size).unwrap_or(usize::MAX));
	}
	Ok(filled)
}

/// Save the files of `triggers` in an inbox the caller holds, `filled` so far,
/// or skip each with why the inbox is not ready.
async fn save<R: Rooms>(
	(rooms, store): (&R, &Store),
	(workdir, turn): (&Path, TurnId),
	triggers: &[Trigger],
	(filled, ends): (Result<Filled, Failure>, Option<Instant>),
	stop: impl Future<Output = ()>,
) -> Vec<Vec<Fetched>> {
	let (mut filled, unready) = match filled {
		Ok(filled) => (filled, None),
		Err(reason) => (Filled::default(), Some(reason.message)),
	};
	// Why the fetches ended, once they have. A fetch observes the end at its
	// next read, so no write is dropped between its steps.
	let ended = Cell::new(None);
	let ending = async {
		let why = tokio::select! {
			biased;
			() = stop => STOPPED,
			() = async {
				match ends {
					Some(ends) => sleep_until(ends).await,
					None => std::future::pending().await,
				}
			} => OUT_OF_TIME,
		};
		ended.set(Some(why));
	};
	let mut ending = pin!(ending);
	let mut outcomes = Vec::new();
	for trigger in triggers {
		let mut row = Vec::new();
		for file in &trigger.files {
			let fetch = async |destination: &Path| {
				// The end is polled only by a fetch, and never again once it
				// came. An end that came before the inbox was held is `unready`.
				if let Some(why) = unready.as_deref().or(ended.get()) {
					return Err(why.to_owned());
				}
				if ends.is_some_and(|ends| Instant::now() >= ends) {
					return Err(OUT_OF_TIME.to_owned());
				}
				match rooms.fetch(file, destination, ending.as_mut()).await {
					Ok(_) => Ok(()),
					Err(error) => Err(ended
						.get()
						.map_or_else(|| format!("it could not be fetched: {error}"), str::to_owned)),
				}
			};
			row.push(match filled.save(workdir, turn, file, fetch).await {
				Ok(place) => Fetched::Saved(place.display().to_string()),
				Err(Unsaved::Refused(limit)) => Fetched::Skipped(limit.message),
				Err(Unsaved::Unfetched(reason)) => {
					store.log(&format!("turn {}: attachment {}: {reason}", turn.0, filled.last));
					Fetched::Skipped(reason)
				}
			});
		}
		outcomes.push(row);
	}
	outcomes
}

/// Remove what was saved for the finished `turn` once this holds its inbox,
/// which waits for the write under way there. A `stop` that comes during the
/// wait leaves it to the sweep at the next start, because a command's write
/// can outlast the stop.
pub async fn remove_after_writes(store: &Store, stem: &str, turn: TurnId, stop: impl Future<Output = ()>) {
	match hold(store.root(), turn, stop).await {
		Ok(Some(_held)) => remove(store, stem, turn),
		Ok(None) => {}
		// best-effort: the sweep at the next start removes what stays.
		Err(reason) => store.log(&format!("turn {}: {reason}", turn.0)),
	}
}

/// Remove what was saved for `turn`, for a caller that holds its inbox.
fn remove(store: &Store, stem: &str, turn: TurnId) {
	if let Err(reason) = clear(&store::work_dir(store.root(), stem), turn) {
		// best-effort: the saved files are a copy, and the sweep at the next
		// start removes them again.
		store.log(&format!("turn {}: {reason}", turn.0));
	}
}

#[cfg(test)]
pub(crate) mod tests;
