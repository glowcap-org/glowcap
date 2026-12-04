//! Where kept lines persist: one JSONL file per room under `history/`, one
//! row per line, appended in place and compacted back to the kept tail once
//! the file has grown past the compaction point. Retention lives in the
//! policy's index. This worker only persists what the index admitted, one
//! change at a time, in order. The directory is leased to one server, so two
//! servers pointed at one state directory refuse rather than interleave, and a
//! staging file a crashed compaction left behind is swept before restore.
use super::super::error::Error;
use rooms_application::server::history::{
	self, COMPACT_AT, DISK_BYTES, FILE_BYTES, Index, KeptLine, LINES_KEPT, Persist, ROOM_FILES, decode_line,
	encode_line, file_name, room_of_file,
};
use rooms_application::server::rooms::LineNumbers;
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
			return Err(refuse(format!("room history has an invalid filename {name:?}")));
		};
		let bytes = entry.metadata()?.len();
		if bytes > FILE_BYTES as u64 {
			return Err(refuse(format!("room history file {name:?} exceeds {FILE_BYTES} bytes")));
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
	for room in rooms {
		let tail = backend.load(&room)?;
		observed = observed.max(tail.last().map_or(0, |line| line.id.get()));
		index.restore_room(&room, tail).map_err(|e| refuse(e.to_string()))?;
	}
	let numbering = numbering::reserve(&backend.directory, had_files, observed)?;
	for evicted in index.take_evicted() {
		backend.replace(&evicted, [].iter())?;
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

impl Backend {
	fn file_for(&self, room: &str) -> PathBuf {
		self.directory.path().join(file_name(room))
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
	/// Read a bounded file and keep only its retained tail.
	fn load(&mut self, room: &str) -> Result<Vec<KeptLine>, Error> {
		let file = match fs::File::open(self.file_for(room)) {
			Ok(file) => file,
			Err(error) if error.kind() == io::ErrorKind::NotFound => {
				self.grown.insert(room.into(), 0);
				return Ok(Vec::new());
			}
			Err(error) => return Err(error.into()),
		};
		let mut bytes = Vec::new();
		file.take(FILE_BYTES as u64 + 1).read_to_end(&mut bytes)?;
		if bytes.len() > FILE_BYTES {
			return Err(refuse(format!("room history for {room} exceeds {FILE_BYTES} bytes")));
		}
		let mut lines: VecDeque<KeptLine> = VecDeque::new();
		let mut count = 0;
		let terminated = bytes.ends_with(b"\n");
		let complete = bytes.strip_suffix(b"\n").unwrap_or(&bytes);
		let mut rows = complete.split(|byte| *byte == b'\n').peekable();
		while let Some(row) = rows.next().filter(|_| !bytes.is_empty()) {
			let torn = !terminated && rows.peek().is_none();
			if row.is_empty() {
				return Err(refuse(format!("room history for {room} contains an empty row")));
			}
			let row = match std::str::from_utf8(row) {
				Ok(row) => row,
				Err(error) if torn && error.error_len().is_none() => break,
				Err(_) => return Err(refuse(format!("room history for {room} is not UTF-8"))),
			};
			let line = match decode_line(row) {
				Ok(line) => line,
				// An append can tear only at the file's unfinished final row.
				// Every complete row is state, never silently skipped.
				Err(history::Error::Json) if torn => break,
				Err(history::Error::Earlier) => {
					return Err(refuse(format!(
						"room history for {room} predates durable line numbers. Stop the server and move {} aside to start room history over",
						self.directory.path().display()
					)));
				}
				Err(error) => return Err(refuse(format!("room history for {room}: {error}"))),
			};
			if lines.back().is_some_and(|previous| previous.id.get() >= line.id.get()) {
				return Err(refuse(format!("room history for {room} has unordered line numbers")));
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
			self.replace(room, lines.iter())?;
		} else {
			self.grown.insert(room.into(), count);
		}
		Ok(Vec::from(lines))
	}
	fn append(&mut self, room: &str, line: &KeptLine, evicted: Option<&str>) -> Result<(), Error> {
		let count = self.grown.get(room).copied().unwrap_or(0) + 1;
		if count >= COMPACT_AT {
			let mut tail = self.load(room)?;
			tail.push(line.clone());
			if tail.len() > LINES_KEPT {
				tail.drain(..tail.len() - LINES_KEPT);
			}
			self.replace(room, tail.iter())?;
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
		if let Some(evicted) = evicted {
			self.replace(evicted, [].iter())?;
		}
		Ok(())
	}
	/// Replace the retained tail atomically or unlink an empty room file.
	fn replace<'a>(&mut self, room: &str, tail: impl ExactSizeIterator<Item = &'a KeptLine>) -> Result<(), Error> {
		let count = tail.len();
		if count == 0 {
			return self.erase(room);
		}
		let mut text = String::new();
		for line in tail {
			text.push_str(&encode_line(line));
			text.push('\n');
		}
		atomic::replace(&self.directory, &file_name(room), std::iter::once(text.as_bytes()))?;
		self.grown.insert(room.into(), count);
		Ok(())
	}

	pub(super) fn persist(&mut self, change: Persist) -> Result<(), (&'static str, Error)> {
		match change {
			Persist::Append { room, line, evicted } => self
				.append(&room, &line, evicted.as_deref())
				.map_err(|e| ("keep a line", e)),
			Persist::Replace { room, tail } => self
				.replace(&room, tail.iter().map(std::sync::Arc::as_ref))
				.map_err(|e| ("persist a room's kept lines", e)),
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use rooms_testing::scratch::Scratch;

	fn restore_blocking(directory: PathBuf) -> Result<(Backend, Index), Error> {
		let Opened { backend, index, .. } = open_blocking(directory, true, None)?;
		Ok((backend, index.unwrap()))
	}

	fn kept(text: &str) -> KeptLine {
		kept_as(3, text)
	}

	fn kept_as(id: u64, text: &str) -> KeptLine {
		let row = format!(
			r#"{{"version":2,"id":{id},"from":"ada","text":{},"at":7}}"#,
			serde_json::json!(text)
		);
		decode_line(&row).unwrap()
	}

	#[test]
	fn a_crashed_compaction_is_swept_and_the_room_still_restores() {
		let temp = Scratch::create("history");
		let room = temp.join(file_name("general"));
		drop(restore_blocking(temp.to_path_buf()).unwrap());
		fs::write(&room, format!("{}\n", encode_line(&kept("kept")))).unwrap();
		let debris = temp.join(".general.jsonl.tmp-1-1");
		fs::write(&debris, b"half a compaction").unwrap();
		let (_backend, index) = restore_blocking(temp.to_path_buf()).expect("restores past the debris");
		assert!(!debris.exists(), "the staging file is gone");
		assert_eq!(index.read("general", 10).count(), 1);
	}

	#[test]
	fn a_restart_reserves_fresh_numbers_when_no_append_reached_disk() {
		let temp = Scratch::create("history");
		let (mut backend, _index) = restore_blocking(temp.to_path_buf()).unwrap();
		let first_mark: u64 = fs::read_to_string(temp.join(numbering::FILE))
			.unwrap()
			.trim()
			.parse()
			.unwrap();
		backend.append("general", &kept_as(1, "one"), None).unwrap();
		backend.replace("general", [].iter()).unwrap();
		assert!(!temp.join(file_name("general")).exists());
		drop(backend);

		let (backend, index) = restore_blocking(temp.to_path_buf()).unwrap();
		let second_mark: u64 = fs::read_to_string(temp.join(numbering::FILE))
			.unwrap()
			.trim()
			.parse()
			.unwrap();
		assert!(second_mark > first_mark);
		assert_eq!(index.read("general", 9).count(), 0);
		drop(backend);
	}

	#[test]
	fn a_second_server_on_the_same_history_directory_is_refused() {
		let temp = Scratch::create("history");
		let (_held, _index) = restore_blocking(temp.to_path_buf()).unwrap();
		let refused = restore_blocking(temp.to_path_buf()).err().expect("the lease is held");
		assert!(
			refused.to_string().contains("already held by another server"),
			"names the holder: {refused}"
		);
	}

	#[test]
	fn a_new_room_file_is_created_and_appended_to() {
		let temp = Scratch::create("history");
		let (mut backend, _index) = restore_blocking(temp.to_path_buf()).unwrap();
		backend.append("general", &kept_as(1, "first"), None).unwrap();
		backend.append("general", &kept_as(2, "second"), None).unwrap();
		let text = fs::read_to_string(temp.join(file_name("general"))).unwrap();
		assert_eq!(text.lines().count(), 2);
		assert_eq!(backend.grown["general"], 2);
	}
	#[test]
	fn an_unterminated_tail_is_repaired_before_the_next_append() {
		let complete = encode_line(&kept_as(2, "second"));
		let partial_utf8 = b"{\"from\":\"\xc3";
		for (tail, retained, next) in [
			(b"{".as_slice(), 1, 2),
			(complete.as_bytes(), 2, 3),
			(partial_utf8.as_slice(), 1, 2),
		] {
			let temp = Scratch::create("history");
			let path = temp.join(file_name("general"));
			drop(restore_blocking(temp.to_path_buf()).unwrap());
			let mut bytes = format!("{}\n", encode_line(&kept_as(1, "first"))).into_bytes();
			bytes.extend_from_slice(tail);
			fs::write(&path, bytes).unwrap();
			let (mut backend, index) = restore_blocking(temp.to_path_buf()).unwrap();
			assert_eq!(index.read("general", 10).count(), retained);
			assert_eq!(index.read("general", 10).last().unwrap().id.get(), next - 1);
			backend.append("general", &kept_as(next, "following"), None).unwrap();
			drop(backend);
			let (_backend, index) = restore_blocking(temp.to_path_buf()).unwrap();
			assert_eq!(index.read("general", 10).count(), retained + 1);
			assert_eq!(index.read("general", 10).last().unwrap().id.get(), next);
		}
	}

	fn mark(path: &std::path::Path) -> u64 {
		fs::read_to_string(path).unwrap().trim().parse().unwrap()
	}

	#[test]
	fn retention_can_be_disabled_without_reusing_reserved_numbers() {
		let temp = Scratch::create("history");
		let reservation = temp.join(numbering::FILE);
		let Opened { index, .. } = open_blocking(temp.to_path_buf(), false, None).unwrap();
		assert!(index.is_none());
		let first = mark(&reservation);

		let (mut backend, _) = restore_blocking(temp.to_path_buf()).unwrap();
		backend.append("general", &kept_as(first, "kept"), None).unwrap();
		let second = mark(&reservation);
		assert!(second > first);
		drop(backend);

		let before = fs::read(temp.join(file_name("general"))).unwrap();
		let Opened { index, .. } = open_blocking(temp.to_path_buf(), false, None).unwrap();
		assert!(index.is_none());
		assert!(mark(&reservation) > second);
		assert_eq!(fs::read(temp.join(file_name("general"))).unwrap(), before);
	}
}
