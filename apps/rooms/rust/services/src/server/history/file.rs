//! Where kept lines persist: one JSONL file per room under `history/`, one
//! row per line, appended in place and compacted back to the kept tail once
//! the file has grown past the compaction point. Retention lives in the
//! policy's index. This worker only persists what the index admitted, one
//! change at a time, in order. The directory is leased to one server, so two
//! servers pointed at one state directory refuse rather than interleave, and a
//! staging file a crashed compaction left behind is swept before restore.
use super::super::error::Error;
use rooms_application::server::history::{
	self, COMPACT_AT, DISK_BYTES, FILE_BYTES, Index, KeptLine, LINES_KEPT, Persist, ROOM_FILES, decode_header,
	decode_line, encode_header, encode_line, file_name, room_of_file, same_room,
};
use rooms_application::{room::threads::Threads, server::rooms::LineNumbers};
use rooms_platform::storage::{Directory, StorageError, atomic};
use std::{
	collections::{BTreeMap, VecDeque},
	fs,
	io::{self, Read, Write},
	path::PathBuf,
};

mod numbering;

const LOCK: &str = "history.lock";

/// The file backend's own state: the leased directory and, per room, how
/// many rows its file holds, for compaction.
pub(in super::super) struct Backend {
	directory: Directory,
	grown: BTreeMap<String, usize>,
}

pub(in super::super) struct Opened {
	pub(in super::super) numbering: LineNumbers,
	pub(in super::super) backend: Backend,
	pub(in super::super) index: Option<Index>,
}

/// Reserve line numbers under the directory lease before serving rooms.
/// With retention enabled, also restore and start tracking their kept lines.
pub(in super::super) async fn open(
	directory: PathBuf,
	keep: bool,
	pending_delete: Option<String>,
) -> Result<Opened, Error> {
	tokio::task::spawn_blocking(move || open_blocking(directory, keep, pending_delete.as_deref()))
		.await
		.map_err(|e| Error::Worker(e.to_string()))?
}

fn refuse(what: impl Into<String>) -> Error {
	Error::History(what.into())
}

fn open_blocking(directory: PathBuf, keep: bool, pending_delete: Option<&str>) -> Result<Opened, Error> {
	// The lease is the writability probe, the exclusion that keeps a second
	// server off this directory, and the sweep of any staging file a crashed
	// compaction left: `Directory::open` does all three.
	let directory = Directory::open(directory, LOCK).map_err(|error| match error {
		StorageError::InUse(path) => refuse(format!(
			"room history in {} is already held by another server",
			path.display()
		)),
		other => Error::from(other),
	})?;
	let mut backend = Backend {
		directory,
		grown: BTreeMap::new(),
	};
	if let Some(room) = pending_delete {
		backend.erase(room)?;
	}
	if !keep {
		// Kept lines stay on disk while retention is off. The worker can
		// still finish a Forget, and numbering starts from a new reservation.
		let had_files = has_room_file(&backend.directory)?;
		let numbering = numbering::reserve(&backend.directory, had_files, 0)?;
		return Ok(Opened {
			numbering,
			backend,
			index: None,
		});
	}
	let mut rooms = Vec::new();
	let mut disk_bytes = 0u64;
	for entry in fs::read_dir(backend.directory.path())? {
		let entry = entry?;
		let name = entry.file_name();
		let name = name.to_string_lossy().into_owned();
		if name == LOCK {
			continue;
		}
		if !entry.file_type()?.is_file() {
			return Err(refuse(format!("room history contains unexpected entry {name:?}")));
		}
		if name == numbering::FILE {
			continue;
		}
		let Some(room) = room_of_file(&name) else {
			return Err(backend.refuse_files(&[&name], "no room has that file name"));
		};
		let bytes = entry.metadata()?.len();
		if bytes > FILE_BYTES as u64 {
			return Err(backend.unreadable(&room, format_args!("it exceeds {FILE_BYTES} bytes")));
		}
		disk_bytes += bytes;
		if disk_bytes > DISK_BYTES as u64 {
			return Err(refuse(format!(
				"room history exceeds its {DISK_BYTES}-byte disk ceiling"
			)));
		}
		rooms.push(room);
		if rooms.len() > ROOM_FILES {
			return Err(refuse(format!(
				"room history contains more than {ROOM_FILES} recoverable room files"
			)));
		}
	}
	rooms.sort();
	let mut index = Index::default();
	let had_files = !rooms.is_empty();
	let mut observed = 0;
	let mut restored: Vec<String> = Vec::with_capacity(rooms.len());
	for room in rooms {
		// At startup a file the server cannot open or read is that file's
		// refusal; during compaction the same failure is the append's.
		let Loaded { tail, next, threads } = backend.load(&room).map_err(|error| match error {
			Error::Io(error) => backend.unreadable(&room, error),
			other => other,
		})?;
		observed = observed.max(next - 1);
		observed = observed.max(tail.last().map_or(0, |line| line.id.get()));
		index
			.restore_room(&room, tail, next, threads)
			.map_err(|error| match error {
				history::Error::Repeated => {
					let files: Vec<String> = restored
						.iter()
						.filter(|earlier| same_room(earlier, &room))
						.chain([&room])
						.map(|room| file_name(room))
						.collect();
					let files: Vec<&str> = files.iter().map(String::as_str).collect();
					backend.refuse_files(
						&files,
						"they hold one room, and the server cannot tell which one is the room's",
					)
				}
				error => backend.unreadable(&room, error),
			})?;
		restored.push(room);
	}
	let numbering = numbering::reserve(&backend.directory, had_files, observed)?;
	for evicted in index.take_evicted() {
		backend.replace(&evicted, [].iter(), 1, &Threads::default())?;
	}
	Ok(Opened {
		numbering,
		backend,
		index: Some(index),
	})
}

fn has_room_file(directory: &Directory) -> Result<bool, Error> {
	for entry in fs::read_dir(directory.path())? {
		let entry = entry?;
		if room_of_file(&entry.file_name().to_string_lossy()).is_some() {
			return Ok(true);
		}
	}
	Ok(false)
}

/// One room's retained rows and the last checkpoint of its open threads.
struct Loaded {
	tail: Vec<KeptLine>,
	next: u64,
	threads: Threads,
}

impl Backend {
	fn file_for(&self, room: &str) -> PathBuf {
		self.directory.path().join(file_name(room))
	}
	/// Refuse startup over history files by their paths, with the one thing
	/// an operator does about it: move one file out. `line-numbers` stays in
	/// place, so the room continues above every number a moved file used.
	/// Every startup refusal about a room's file is built here.
	fn refuse_files(&self, names: &[&str], why: impl core::fmt::Display) -> Error {
		let directory = self.directory.path();
		let paths: Vec<String> = names
			.iter()
			.map(|name| directory.join(name).display().to_string())
			.collect();
		let (files, which, kept) = match names {
			[_] => ("file", "that one file", "That room starts with no kept lines"),
			_ => ("files", "one of them", "The room keeps the other file's lines"),
		};
		refuse(format!(
			"room history {files} {} cannot be restored: {why}. Stop the server, move {which} out of {}, and start the server again. {kept}, and its line numbers continue above every earlier line",
			paths.join(" and "),
			directory.display()
		))
	}
	fn unreadable(&self, room: &str, why: impl core::fmt::Display) -> Error {
		self.refuse_files(&[&file_name(room)], why)
	}
	/// Unlink the exact room. Sync even after NotFound, because replay can
	/// inherit an unlink that was visible before its directory was synced.
	pub(super) fn erase(&mut self, room: &str) -> Result<(), Error> {
		match fs::remove_file(self.file_for(room)) {
			Ok(()) => {}
			Err(error) if error.kind() == io::ErrorKind::NotFound => {}
			Err(error) => return Err(error.into()),
		}
		self.directory.sync()?;
		self.grown.remove(room);
		Ok(())
	}
	/// Read a bounded file and keep only its retained tail. The optional
	/// header records the threads before its next number. Rows from that
	/// number onward replay onto the set.
	fn load(&mut self, room: &str) -> Result<Loaded, Error> {
		let file = match fs::File::open(self.file_for(room)) {
			Ok(file) => file,
			Err(error) if error.kind() == io::ErrorKind::NotFound => {
				self.grown.insert(room.into(), 0);
				return Ok(Loaded {
					tail: Vec::new(),
					next: 1,
					threads: Threads::default(),
				});
			}
			Err(error) => return Err(error.into()),
		};
		let mut bytes = Vec::new();
		file.take(FILE_BYTES as u64 + 1).read_to_end(&mut bytes)?;
		if bytes.len() > FILE_BYTES {
			return Err(self.unreadable(room, format_args!("it exceeds {FILE_BYTES} bytes")));
		}
		let mut lines: VecDeque<KeptLine> = VecDeque::new();
		let mut count = 0;
		let mut next = 1;
		let mut threads = Threads::default();
		let terminated = bytes.ends_with(b"\n");
		let complete = bytes.strip_suffix(b"\n").unwrap_or(&bytes);
		let mut rows = complete.split(|byte| *byte == b'\n').peekable();
		let mut first = true;
		while let Some(row) = rows.next().filter(|_| !bytes.is_empty()) {
			let at_start = core::mem::take(&mut first);
			let torn = !terminated && rows.peek().is_none();
			if row.is_empty() {
				return Err(self.unreadable(room, "it contains an empty row"));
			}
			let row = match std::str::from_utf8(row) {
				Ok(row) => row,
				Err(error) if torn && error.error_len().is_none() => break,
				Err(_) => return Err(self.unreadable(room, "it is not UTF-8")),
			};
			if at_start && let Some(header) = decode_header(row).map_err(|error| self.unreadable(room, error))? {
				next = header.next;
				threads = header.threads;
				continue;
			}
			let line = match decode_line(row) {
				Ok(line) => line,
				// An append can tear only at the file's unfinished final row.
				// Every complete row is state, never silently skipped.
				Err(history::Error::Json) if torn => break,
				Err(error) => return Err(self.unreadable(room, error)),
			};
			if lines.back().is_some_and(|previous| previous.id.get() >= line.id.get()) {
				return Err(self.unreadable(room, "its line numbers are out of order"));
			}
			if line.id.get() >= next {
				threads.note(line.place, line.id);
			}
			if lines.len() == LINES_KEPT {
				lines.pop_front();
			}
			lines.push_back(line);
			count += 1;
		}
		if !bytes.is_empty() && !terminated {
			// Repair an interrupted final write before the next append can
			// turn its bytes into a complete invalid row.
			self.replace(room, lines.iter(), next, &threads)?;
		} else {
			self.grown.insert(room.into(), count);
		}
		Ok(Loaded {
			tail: Vec::from(lines),
			next,
			threads,
		})
	}
	fn append(
		&mut self,
		room: &str,
		line: &KeptLine,
		threads: Option<&Threads>,
		evicted: &[String],
	) -> Result<(), Error> {
		let count = self.grown.get(room).copied().unwrap_or(0) + 1;
		if let Some(threads) = threads {
			self.replace(room, std::iter::once(line), line.id.get() + 1, threads)?;
		} else if count >= COMPACT_AT {
			let Loaded {
				mut tail,
				next,
				mut threads,
			} = self.load(room)?;
			threads.note(line.place, line.id);
			tail.push(line.clone());
			if tail.len() > LINES_KEPT {
				tail.drain(..tail.len() - LINES_KEPT);
			}
			self.replace(room, tail.iter(), next, &threads)?;
		} else {
			let mut row = encode_line(line);
			row.push('\n');
			let path = self.file_for(room);
			// A room's first line creates its file, and a file the directory
			// has not been synced for can vanish with the power, taking the
			// lines the server said it kept. So the directory is synced once,
			// on creation; later appends only sync the file.
			let created = match fs::OpenOptions::new().write(true).create_new(true).open(&path) {
				Ok(file) => Some(file),
				Err(error) if error.kind() == io::ErrorKind::AlreadyExists => None,
				Err(error) => return Err(error.into()),
			};
			let mut file = match created {
				Some(file) => {
					self.directory.sync()?;
					file
				}
				None => fs::OpenOptions::new().append(true).open(&path)?,
			};
			file.write_all(row.as_bytes())?;
			file.sync_all()?;
			self.grown.insert(room.into(), count);
		}
		for evicted in evicted {
			self.replace(evicted, [].iter(), 1, &Threads::default())?;
		}
		Ok(())
	}
	/// Write a room's kept tail as its file. The file opens with a header row
	/// when `next` is above the tail's last id plus one, so a withdrawn line's
	/// id stays spent, or when the room has threads open. The header's next id
	/// is never below the tail's, so no row in the file moves the threads again.
	/// The file is deleted when it would hold nothing.
	fn replace<'a>(
		&mut self,
		room: &str,
		tail: impl ExactSizeIterator<Item = &'a KeptLine>,
		next: u64,
		threads: &Threads,
	) -> Result<(), Error> {
		let count = tail.len();
		let mut text = String::new();
		let mut following = 1;
		for line in tail {
			text.push_str(&encode_line(line));
			text.push('\n');
			following = line.id.get() + 1;
		}
		if next > following || !threads.is_empty() {
			text.insert_str(0, &format!("{}\n", encode_header(next.max(following), threads)));
		}
		if text.is_empty() {
			return self.erase(room);
		}
		atomic::replace(&self.directory, &file_name(room), std::iter::once(text.as_bytes()))?;
		self.grown.insert(room.into(), count);
		Ok(())
	}
	pub(super) fn persist(&mut self, change: Persist) -> Result<(), (&'static str, Error)> {
		match change {
			Persist::Append {
				room,
				line,
				threads,
				evicted,
			} => self
				.append(&room, &line, threads.as_ref(), &evicted)
				.map_err(|e| ("keep a line", e)),
			Persist::Replace {
				room,
				tail,
				next,
				threads,
			} => self
				.replace(&room, tail.iter().map(std::sync::Arc::as_ref), next, &threads)
				.map_err(|e| ("persist a room's kept lines", e)),
		}
	}
}

#[cfg(test)]
mod tests;
