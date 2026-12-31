//! What a room keeps of its own conversation, when this server keeps any.
//! Retention is one policy with two ceilings: a room keeps its last
//! [LINES_KEPT] lines, and the whole server keeps at most [LINES_KEPT_TOTAL]
//! lines across at most [ROOMS_KEPT] rooms. Many busy rooms therefore hold
//! fewer than [LINES_KEPT] each, and when the server-wide ceiling is reached
//! the room whose last line is oldest is let go whole rather than trimmed.
//! A backend only persists what this index admitted, in the JSON row form
//! `encode_line` writes, so a history directory is portable between
//! deployments.
use crate::{
	room::{
		act::Act,
		inbox::MAX_NICK,
		line::MAX_LINE_BYTES,
		message::LineId,
		place::{Place, ThreadWord},
		threads::Threads,
	},
	server::document::{MAX_DURABLE_ROOM, MAX_HISTORY_KEY_BYTES},
};
use alloc::{
	collections::{BTreeMap, btree_map::Entry},
	string::{String, ToString},
	sync::Arc,
	vec::Vec,
};

mod format;
pub use format::{
	FILE_NAME_BYTES, Header, MAX_HEADER_BYTES, MAX_ROW_BYTES, STAGED_NAME_BYTES, decode_header, decode_line,
	encode_header, encode_line, file_name, room_of_file,
};

/// One room's visible tail.
pub const LINES_KEPT: usize = 500;
/// Whole-server resident bounds. At the line limit the text held is at most
/// 32 MiB of UTF-8, plus each line's bounded name and links.
pub const LINES_KEPT_TOTAL: usize = 4_096;
pub const ROOMS_KEPT: usize = 256;
/// Past this many rows on disk, a room file is rewritten to the kept tail.
pub const COMPACT_AT: usize = LINES_KEPT * 2;
/// One room file at its most rows. An append that would make the file's
/// [COMPACT_AT]th row compacts it instead, so the file holds at most one row
/// fewer, after one header row.
pub const FILE_BYTES: usize = (COMPACT_AT - 1) * MAX_ROW_BYTES + MAX_HEADER_BYTES;
/// The most room files that can hold more than [LINES_KEPT] rows at once.
/// Rows that leave a room's window stay in its file until compaction only
/// while the index holds [LINES_KEPT] of the room's lines. Every other
/// change rewrites the file to the index's tail or deletes it.
const LARGE_FILES: usize = LINES_KEPT_TOTAL / LINES_KEPT;
/// The pre-read ceiling for the whole history directory. Its largest state
/// is an append's crash window: the line is on disk and the rooms it evicted
/// are not yet deleted, so the directory holds every file the index held
/// within both limits, plus that one row, perhaps in a new room's file:
/// - `LARGE_FILES` files at [FILE_BYTES] each. A large file holds
///   [COMPACT_AT] - 1 rows for [LINES_KEPT] lines, so the directory is
///   largest when as many files as the index allows are large. A row
///   appended to one keeps it within [FILE_BYTES].
/// - The lines those leave, one row each, in the other files, and the
///   appended row.
/// - A header row in every file, the surplus one [ROOM_FILES] admits
///   included.
pub const DISK_BYTES: usize =
	LARGE_FILES * FILE_BYTES + (LINES_KEPT_TOTAL % LINES_KEPT + 1) * MAX_ROW_BYTES + ROOM_FILES * MAX_HEADER_BYTES;
/// Append and whole-room deletion are two filesystem operations, so a crash
/// may leave one surplus room standing. Startup admits exactly that one.
pub const ROOM_FILES: usize = ROOMS_KEPT + 1;
const LINE_VERSION: u64 = 2;

/// One retained row.
///
/// `id` identifies a line within its room. A server with durable history
/// reserves a range before it starts, so a line that reached readers before
/// its write reached disk still spends its number. A registered publication
/// also retains its counter when it goes dormant within a run.
/// An id grants no authority. A restored row has no `Token`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct KeptLine {
	pub id: LineId,
	pub from: String,
	pub text: String,
	pub previews: crate::open_graph::Selection,
	pub links: crate::room::links::LineLinks,
	/// Where the line belongs. A thread's lines are kept in the same window
	/// as the main stream's.
	pub place: Place,
	/// What the line does to a live object. Only a line in a thread has one.
	pub act: Option<Act>,
	pub at: u64,
	/// The author of a live posting. Cold history rows carry display data only.
	pub author: Option<crate::room::author::Author>,
}

/// A row this process made. Its token is the line capability's exact
/// mutation authority: a restored row has none, so no later room generation
/// can govern it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Token(u64);

#[derive(Clone, Debug, PartialEq, Eq)]
struct Row {
	line: Arc<KeptLine>,
	token: Option<Token>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Room {
	name: String,
	rows: Vec<Row>,
	/// The id the room's next line takes: its high-water mark. It sits above
	/// every id the room has issued, so withdrawing the newest line or letting
	/// the window pass old ones never lowers it, and no id names two lines.
	next: u64,
	/// The threads the room has open, which the window of rows does not
	/// bound. It advances on the same lines the live room's set does, so the
	/// file a room is reopened from holds the set the room last had.
	threads: Threads,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Error {
	RoomName,
	Line,
	Repeated,
	Version,
	/// A row written before the server reserved line numbers.
	Earlier,
	Json,
}
impl core::fmt::Display for Error {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		f.write_str(match self {
			Self::RoomName => "room history has an invalid room identity",
			Self::Line => "room history contains an invalid line",
			Self::Repeated => "room history repeats a room",
			Self::Version => "room history has an unsupported line version",
			Self::Earlier => "room history was written before Rooms reserved line numbers",
			Self::Json => "room history contains invalid JSON",
		})
	}
}
impl core::error::Error for Error {}

/// Whether `room` is 1 to [MAX_DURABLE_ROOM] UTF-16 units, the bound every
/// durable name meets.
#[must_use]
pub fn admits_room(room: &str) -> bool {
	(1..=MAX_DURABLE_ROOM).contains(&room.encode_utf16().take(MAX_DURABLE_ROOM + 1).count())
}

fn validate_room(room: &str) -> Result<(), Error> {
	if (1..=MAX_HISTORY_KEY_BYTES).contains(&room.len()) {
		Ok(())
	} else {
		Err(Error::RoomName)
	}
}

/// Refuse persisted or newly admitted state that no room could have produced.
fn validate_line(line: &KeptLine) -> Result<(), Error> {
	validate_fields(&line.from, &line.text, line.at)?;
	if crate::open_graph::Selection::new(&line.text, line.previews.urls().iter().map(String::as_str)).is_err() {
		return Err(Error::Line);
	}
	// An act is a line in a thread.
	if line.act.is_some() && !matches!(line.place, Place::In(_)) {
		return Err(Error::Line);
	}
	Ok(())
}

/// The cheap half of `validate_line`: the bounds a row's fields hold on
/// their own, before a preview selection is built over the text.
fn validate_fields(from: &str, text: &str, at: u64) -> Result<(), Error> {
	let units = from.encode_utf16().take(MAX_NICK + 1).count();
	if units == 0 || units > MAX_NICK || text.len() > MAX_LINE_BYTES || at > crate::fields::MAX_SAFE_INTEGER {
		return Err(Error::Line);
	}
	Ok(())
}

/// What `record` answers: the new row's token, what to persist, and the
/// row this room let go of to keep its tail at `LINES_KEPT`, when that row
/// was one this process made.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Recorded {
	pub token: Token,
	pub persist: Persist,
	pub retired: Option<Token>,
}

/// What one admitted change asks the backend to persist. Immutable rows are
/// shared with the index and queued tails. Editing replaces only the changed
/// row with a fresh one.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Persist {
	/// One more row for `room`, and the rooms whose whole tails left the index
	/// to make space, whose files are then deleted.
	Append {
		room: String,
		line: Arc<KeptLine>,
		/// The post's open threads when the live room outlasted its old file.
		threads: Option<Threads>,
		evicted: Vec<String>,
	},
	/// The kept tail changed shape: persist it as it now stands, with the
	/// room's `next` id when that is above the tail's last id plus one, so a
	/// withdrawn line's id stays spent, and the threads the room has open.
	/// The file is deleted when no row, no spent id, and no thread remains.
	Replace {
		room: String,
		tail: Vec<Arc<KeptLine>>,
		next: u64,
		threads: Threads,
	},
}

/// The one live tail owner. Every mutation answers what the backend must
/// persist. The adapter queues that work in order. Each effect names a room
/// the way it was first kept, because rooms match without case and a file
/// name keeps it.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Index {
	rooms: BTreeMap<String, Room>,
	lines: usize,
	next_token: u64,
	restored: Vec<String>,
	evicted_at_restore: Vec<String>,
}

/// Whether two names file one room, so one directory may not hold both.
#[must_use]
pub fn same_room(a: &str, b: &str) -> bool {
	fold(a) == fold(b)
}

fn fold(room: &str) -> String {
	room.to_lowercase()
}

impl Index {
	/// Transfer one persisted room tail, oldest first. Rooms past the global
	/// edge are evicted in age order and named by `take_evicted`, so the
	/// adapter deletes their files.
	///
	/// `next` is the room's persisted high-water mark, 1 when its file holds
	/// none. The room numbers on from the larger of it and the last row's id
	/// plus one. `threads` are the threads the file says are open.
	pub fn restore_room(
		&mut self,
		room: &str,
		mut lines: Vec<KeptLine>,
		next: u64,
		threads: Threads,
	) -> Result<(), Error> {
		validate_room(room)?;
		let key = fold(room);
		if self.restored.contains(&key) {
			return Err(Error::Repeated);
		}
		for line in &lines {
			validate_line(line)?;
		}
		if lines.windows(2).any(|pair| pair[0].id.get() >= pair[1].id.get()) {
			return Err(Error::Line);
		}
		if lines.len() > LINES_KEPT {
			lines.drain(..lines.len() - LINES_KEPT);
		}
		if !(1..=LineId::MAX + 1).contains(&next) {
			return Err(Error::Line);
		}
		self.restored.push(key.clone());
		let next = next.max(lines.last().map_or(1, |last| last.id.get() + 1));
		if next == 1 && threads.is_empty() {
			return Ok(());
		}
		self.lines += lines.len();
		self.rooms.insert(
			key,
			Room {
				name: room.into(),
				rows: lines
					.into_iter()
					.map(|line| Row {
						line: Arc::new(line),
						token: None,
					})
					.collect(),
				next,
				threads,
			},
		);
		let evicted = self.evict_past_limits();
		self.evicted_at_restore.extend(evicted);
		Ok(())
	}
	/// Rooms whose files a restore evicted, once.
	pub fn take_evicted(&mut self) -> Vec<String> {
		core::mem::take(&mut self.evicted_at_restore)
	}
	/// Keep one line for a room. The token names this row for the line
	/// capability's later edit or withdrawal. The row is shared with the
	/// caller rather than copied: the caller keeps the same body for the
	/// line it answers edits on and the notice it tells.
	pub fn record(&mut self, room: &str, line: Arc<KeptLine>, live_threads: &Threads) -> Result<Recorded, Error> {
		validate_room(room)?;
		validate_line(&line)?;
		let key = fold(room);
		// A room numbers its lines upward, so a line that does not follow the
		// last one kept could only name a line already kept.
		if self.rooms.get(&key).is_some_and(|held| line.id.get() < held.next) {
			return Err(Error::Line);
		}
		let token = Token(self.next_token);
		self.next_token += 1;
		let (kept, seed_threads) = match self.rooms.entry(key) {
			Entry::Occupied(kept) => (kept.into_mut(), false),
			Entry::Vacant(kept) => (
				kept.insert(Room {
					name: room.into(),
					rows: Vec::new(),
					next: 1,
					threads: live_threads.durable(),
				}),
				!live_threads.is_empty(),
			),
		};
		kept.next = line.id.get() + 1;
		kept.threads.note(line.place, line.id);
		kept.rows.push(Row {
			line: line.clone(),
			token: Some(token),
		});
		let stored = kept.name.clone();
		let threads = seed_threads.then(|| kept.threads.clone());
		self.lines += 1;
		let retired = if kept.rows.len() > LINES_KEPT {
			self.lines -= 1;
			kept.rows.remove(0).token
		} else {
			None
		};
		let evicted = self.evict_past_limits();
		Ok(Recorded {
			token,
			retired,
			persist: Persist::Append {
				room: stored,
				line,
				threads,
				evicted,
			},
		})
	}
	/// Forget only the exact row the calling line capability retained.
	pub fn forget(&mut self, room: &str, token: Token) -> Option<Persist> {
		let key = fold(room);
		let kept = self.rooms.get_mut(&key)?;
		let at = kept.rows.iter().position(|row| row.token == Some(token))?;
		kept.rows.remove(at);
		self.lines -= 1;
		if kept.rows.is_empty() && kept.threads.is_empty() {
			return self.forget_room(room);
		}
		let tail = kept.rows.iter().map(|row| row.line.clone()).collect();
		Some(Persist::Replace {
			room: kept.name.clone(),
			tail,
			next: kept.next,
			threads: kept.threads.clone(),
		})
	}
	/// Forget every line kept for a room whose name is being freed, so the
	/// next room under that name starts with no retained rows or threads.
	/// The empty tail deletes the file. `None` when nothing was kept.
	pub fn forget_room(&mut self, room: &str) -> Option<Persist> {
		let kept = self.rooms.remove(&fold(room))?;
		self.lines -= kept.rows.len();
		Some(Persist::Replace {
			room: kept.name,
			tail: Vec::new(),
			next: 1,
			threads: Threads::default(),
		})
	}
	/// Replace only the exact row the calling line capability retained with
	/// the line as it now reads, shared with the caller the way `record`
	/// shares it. A queued tail keeps the row it was given, so the earlier
	/// value persists as it stood.
	pub fn replace(&mut self, room: &str, token: Token, line: Arc<KeptLine>) -> Result<Option<Persist>, Error> {
		validate_line(&line)?;
		let Some(kept) = self.rooms.get_mut(&fold(room)) else {
			return Ok(None);
		};
		let Some(row) = kept.rows.iter_mut().find(|row| row.token == Some(token)) else {
			return Ok(None);
		};
		if row.line.id != line.id {
			return Err(Error::Line);
		}
		row.line = line;
		Ok(Some(Persist::Replace {
			room: kept.name.clone(),
			tail: kept.rows.iter().map(|row| row.line.clone()).collect(),
			next: kept.next,
			threads: kept.threads.clone(),
		}))
	}
	/// The last `limit` kept lines of one place in a room, oldest first,
	/// borrowed from the rows the index shares so a reader encodes without a
	/// copy. With no word the place is the main stream, a thread's opener
	/// among its lines. With a word it is that thread's own lines.
	pub fn read(&self, room: &str, limit: usize, thread: Option<ThreadWord>) -> impl Iterator<Item = &KeptLine> + '_ {
		let rows = self.rooms.get(&fold(room)).map_or(&[][..], |kept| kept.rows.as_slice());
		let there = move |row: &&Row| match thread {
			None => row.line.place.in_main_stream(),
			Some(word) => row.line.place == Place::In(word),
		};
		let skip = rows.iter().filter(there).count().saturating_sub(limit);
		rows.iter().filter(there).skip(skip).map(|row| &*row.line)
	}
	/// The threads a room has open, as its file last said and its lines since
	/// have changed them. A room that is opened takes this as its own.
	pub fn threads(&self, room: &str) -> Threads {
		self.rooms
			.get(&fold(room))
			.map(|kept| kept.threads.clone())
			.unwrap_or_default()
	}
	/// The number a room's next line takes: its high-water mark, one past the
	/// highest id it has issued, or 1 for a room that has issued none.
	pub(super) fn next_line(&self, room: &str) -> u64 {
		self.rooms.get(&fold(room)).map_or(1, |kept| kept.next)
	}
	/// Whether the index keeps anything of a room: lines, open threads, or a
	/// spent id.
	pub(super) fn holds(&self, room: &str) -> bool {
		self.rooms.contains_key(&fold(room))
	}
	/// The key of every room with kept lines.
	pub(super) fn room_keys(&self) -> impl Iterator<Item = &str> {
		self.rooms.keys().map(String::as_str)
	}
	pub fn rooms(&self) -> usize {
		self.rooms.len()
	}
	pub fn lines(&self) -> usize {
		self.lines
	}
	/// Let rooms go whole, the one whose last line is oldest first, until both
	/// server limits hold. Past the room limit any room relieves it, and a
	/// room with no rows sorts oldest. Past only the line limit, only a room
	/// that holds a row relieves it.
	fn evict_past_limits(&mut self) -> Vec<String> {
		let mut evicted = Vec::new();
		// A pass for the room limit removes a room, and a pass for the line
		// limit removes at least one line, because lines over the limit means
		// some room holds a row. So the loop ends.
		loop {
			let any_room = self.rooms.len() > ROOMS_KEPT;
			if !any_room && self.lines <= LINES_KEPT_TOTAL {
				break;
			}
			let relieving = self.rooms.values().filter(|room| any_room || !room.rows.is_empty());
			let Some(oldest) = relieving.min_by(|a, b| {
				let (a_at, b_at) = (
					a.rows.last().map_or(0, |row| row.line.at),
					b.rows.last().map_or(0, |row| row.line.at),
				);
				a_at.cmp(&b_at).then_with(|| a.name.cmp(&b.name))
			}) else {
				break;
			};
			let oldest = oldest.name.clone();
			let Some(removed) = self.rooms.remove(&fold(&oldest)) else {
				break;
			};
			self.lines -= removed.rows.len();
			evicted.push(oldest);
		}
		evicted
	}
}

impl core::fmt::Display for Token {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		self.0.to_string().fmt(f)
	}
}

#[cfg(test)]
mod tests;
