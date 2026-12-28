//! Acknowledgment journal owned by one blocking worker, independent of history.
//! Appends and acknowledgments append records. Compaction only reclaims a full
//! journal. It serializes borrowed retained rows instead of cloning the inbox.
use super::failure::Failure;
use rooms_application::documents::WriteFailure;
use rooms_application::failure::Retry;
use rooms_platform::storage::{self, Directory, atomic};
use serde::Serialize;
use serde_json::{Value, json};
use std::{collections::BTreeSet, path::PathBuf};

const MAX_BYTES: usize = 16 * 1024 * 1024;
pub(super) const MAX_ROWS: usize = 4096;
/// Rows that leave together when the inbox is full of them, so one `dropped`
/// row stands for them all.
const DROP_ROWS: usize = MAX_ROWS / 8;
/// Bytes that leave together when the inbox is full of them.
const DROP_BYTES: usize = MAX_BYTES / 8;
/// Which of its two bounds a full inbox met.
enum Full {
	Rows,
	Bytes,
}
/// What a row's identifier and line ending add to its body.
const ROW_FRAME: usize = 32;
/// The largest row an inbox holding one `dropped` row has room for.
const LARGEST_ROW: usize = MAX_BYTES - ACK_RESERVE - 256;
/// Rows one `pending` read returns.
const PAGE_ROWS: usize = 64;
// Leave enough room to dismiss every retained identifier even when full.
const ACK_RESERVE: usize = MAX_ROWS * 22 + 64;
const NAME: &str = "events.jsonl";
/// One retained event. The journal owns the identifier so the body stays an
/// arbitrary presentation payload. Serialization renders the identifier first
/// and the body's own keys after it, the row shape clients read.
#[derive(Serialize)]
struct RetainedEvent {
	id: u64,
	#[serde(flatten)]
	body: Value,
}
/// The journal's replay language: one line is an acknowledgment batch, a
/// watermark checkpoint, or a retained event.
enum JournalEntry {
	Ack(Vec<u64>),
	Next(u64),
	Event { id: u64, body: Value },
}
/// Classify one replayed journal line. An acknowledgment batch or a watermark
/// is recognized by its own key. Anything else is a retained event whose
/// identifier moves from the body into the event itself.
fn classify(mut row: Value) -> Result<JournalEntry, Failure> {
	if let Some(ids) = row.get("ack") {
		return Ok(JournalEntry::Ack(serde_json::from_value(ids.clone())?));
	}
	if let Some(next) = row.get("next").and_then(Value::as_u64) {
		return Ok(JournalEntry::Next(next));
	}
	let object = row
		.as_object_mut()
		.ok_or_else(|| Failure::invalid("inbox event has no id"))?;
	let id = object
		.get("id")
		.and_then(Value::as_u64)
		.ok_or_else(|| Failure::invalid("inbox event has no id"))?;
	let body = Value::Object(std::mem::take(object));
	Ok(JournalEntry::Event { id, body })
}
pub struct Inbox {
	directory: Directory,
	rows: Vec<RetainedEvent>,
	next: u64,
	bytes: usize,
	gap: Option<Failure>,
	uncertain: bool,
}
fn write_failure(error: WriteFailure<storage::StorageError>) -> Failure {
	match error {
		WriteFailure::Unchanged(e) => e.into(),
		WriteFailure::Indeterminate(e) => Failure::uncertain(e),
	}
}
impl Inbox {
	pub fn gap(&self) -> Option<Failure> {
		self.gap.clone()
	}
	pub fn open(path: PathBuf) -> Result<Self, Failure> {
		let directory = Directory::open(path, "lock")?;
		let mut this = Self {
			directory,
			rows: Vec::new(),
			next: 1,
			bytes: 0,
			gap: None,
			uncertain: false,
		};
		let raw = storage::read(&this.directory.path().join(NAME), MAX_BYTES)
			.map_err(|e| Failure::new("storage", Retry::AfterStateChange, e))?;
		if let Some(raw) = raw {
			if !raw.is_empty() && !raw.ends_with(b"\n") {
				return Err(Failure::uncertain(
					"inbox has an incomplete write; preserve it and inspect before restart",
				));
			}
			this.bytes = raw.len();
			for line in raw.split(|b| *b == b'\n').filter(|l| !l.is_empty()) {
				match classify(serde_json::from_slice(line)?)? {
					JournalEntry::Ack(ids) => {
						this.remove(&ids.iter().copied().collect());
					}
					JournalEntry::Next(next) => this.next = this.next.max(next),
					JournalEntry::Event { id, body } => {
						if id < this.next {
							return Err(Failure::invalid("inbox identifiers are out of order"));
						}
						this.next = id
							.checked_add(1)
							.ok_or_else(|| Failure::exhausted("inbox identifiers exhausted"))?;
						this.rows.push(RetainedEvent { id, body });
					}
				}
			}
		} else {
			atomic::replace(&this.directory, NAME, [&b""[..]]).map_err(write_failure)?;
		}
		if this.rows.len() > MAX_ROWS {
			return Err(Failure::exhausted("inbox exceeds event budget"));
		}
		let gap = storage::read(&this.directory.path().join("gap.json"), 16 * 1024)
			.map_err(|e| Failure::new("storage", Retry::AfterStateChange, e))?;
		if let Some(gap) = gap {
			this.gap = serde_json::from_slice(&gap)?;
		}
		let active = storage::read(&this.directory.path().join("active.json"), 16)
			.map_err(|e| Failure::new("storage", Retry::AfterStateChange, e))?;
		if let Some(active) = active
			&& serde_json::from_slice::<bool>(&active)?
		{
			this.mark_gap(Failure::uncertain(
				"previous listener did not shut down cleanly; queued events may be missing",
			))?;
		}
		Ok(this)
	}
	pub fn begin(&self) -> Result<(), Failure> {
		atomic::replace(&self.directory, "active.json", [&b"true"[..]]).map_err(write_failure)
	}
	pub fn close(&self) -> Result<(), Failure> {
		// Clearing the active marker must not conceal an unpersisted gap.
		if self.gap.is_some() {
			let bytes = serde_json::to_vec(&self.gap)?;
			atomic::replace(&self.directory, "gap.json", [&bytes[..]]).map_err(write_failure)?;
		}
		atomic::replace(&self.directory, "active.json", [&b"false"[..]]).map_err(write_failure)
	}
	fn compact(&mut self) -> Result<(), Failure> {
		let mut bytes = Vec::new();
		for row in &self.rows {
			serde_json::to_writer(&mut bytes, row)?;
			bytes.push(b'\n');
		}
		serde_json::to_writer(&mut bytes, &json!({"next": self.next}))?;
		bytes.push(b'\n');
		if let Err(error) = atomic::replace(&self.directory, NAME, [&bytes[..]]) {
			return Err(self.journal_failure(error));
		}
		self.bytes = bytes.len();
		Ok(())
	}
	/// Compaction and refusal belong to the byte budget. Callers render their
	/// own newline-delimited record so event and acknowledgment rows share one
	/// writer.
	fn write(&mut self, bytes: &[u8], limit: usize) -> Result<(), Failure> {
		if !self.room(bytes.len(), limit)? {
			return Err(Failure::exhausted("inbox is full; dismiss reviewed events"));
		}
		if let Err(error) = atomic::append(&self.directory, NAME, bytes) {
			return Err(self.journal_failure(error));
		}
		self.bytes += bytes.len();
		Ok(())
	}
	fn journal_failure(&mut self, error: WriteFailure<storage::StorageError>) -> Failure {
		self.uncertain |= matches!(&error, WriteFailure::Indeterminate(_));
		write_failure(error)
	}
	/// Whether `len` more bytes fit under `limit`, after compacting if needed.
	fn room(&mut self, len: usize, limit: usize) -> Result<bool, Failure> {
		if self.uncertain {
			return Err(Failure::uncertain(
				"inbox needs restart to reconcile an uncertain write",
			));
		}
		if self.bytes + len > limit {
			self.compact()?;
		}
		Ok(self.bytes + len <= limit)
	}
	/// Record an event. A full inbox makes room by dropping its oldest rows,
	/// so recording stops only when a write fails. An event too large for an
	/// empty inbox is recorded as dropped.
	pub fn append(&mut self, row: Value) -> Result<u64, Failure> {
		if let Some(gap) = &self.gap {
			return Err(gap.clone());
		}
		let mut need = serde_json::to_vec(&row)?.len() + ROW_FRAME;
		let row = if need > LARGEST_ROW {
			need = 2 * ROW_FRAME;
			json!({"dropped": 1})
		} else {
			row
		};
		if self.rows.len() >= MAX_ROWS {
			self.drop_oldest(Full::Rows)?;
		}
		while !self.room(need, MAX_BYTES - ACK_RESERVE)? {
			// Dropping a lone count only writes it again.
			if self.rows.len() <= 1 && self.rows.first().is_none_or(|row| !row.body["dropped"].is_null()) {
				return Err(Failure::exhausted("inbox cannot make room for an event"));
			}
			self.drop_oldest(Full::Bytes)?;
		}
		self.record(row)
	}
	/// Drop the oldest rows and leave one row that counts them, with the
	/// rows any earlier count among them stood for.
	fn drop_oldest(&mut self, full: Full) -> Result<(), Failure> {
		let leaving = match full {
			Full::Rows => DROP_ROWS.min(self.rows.len()),
			Full::Bytes => {
				let mut freed = 0;
				let rows = self.rows.iter().take_while(|row| {
					let more = freed < DROP_BYTES;
					// tolerant: a row that cannot be measured frees nothing in
					// this count, and the rows after it leave as well.
					freed += serde_json::to_vec(row).map_or(0, |bytes| bytes.len());
					more
				});
				rows.count()
			}
		};
		let leaving = &self.rows[..leaving];
		let count: u64 = leaving
			.iter()
			.map(|row| row.body["dropped"].as_u64().unwrap_or(1))
			.sum();
		let ids: Vec<_> = leaving.iter().map(|row| row.id).collect();
		let next = self
			.next
			.checked_add(1)
			.ok_or_else(|| Failure::exhausted("inbox identifiers exhausted"))?;
		let counted = RetainedEvent {
			id: self.next,
			body: json!({"dropped": count}),
		};
		// One write carries both lines, so a failure leaves the rows or their
		// count and never neither.
		let mut bytes = serde_json::to_vec(&json!({"ack": ids}))?;
		bytes.push(b'\n');
		bytes.extend(serde_json::to_vec(&counted)?);
		bytes.push(b'\n');
		self.write(&bytes, MAX_BYTES)?;
		self.rows.drain(..ids.len());
		self.next = next;
		self.rows.push(counted);
		Ok(())
	}
	fn record(&mut self, row: Value) -> Result<u64, Failure> {
		let next = self
			.next
			.checked_add(1)
			.ok_or_else(|| Failure::exhausted("inbox identifiers exhausted"))?;
		let event = RetainedEvent {
			id: self.next,
			body: row,
		};
		let mut bytes = serde_json::to_vec(&event)?;
		bytes.push(b'\n');
		self.write(&bytes, MAX_BYTES - ACK_RESERVE)?;
		let id = event.id;
		self.next = next;
		self.rows.push(event);
		Ok(id)
	}
	fn remove(&mut self, ids: &BTreeSet<u64>) -> usize {
		let before = self.rows.len();
		self.rows.retain(|row| !ids.contains(&row.id));
		before - self.rows.len()
	}
	pub fn acknowledge(&mut self, ids: &[u64]) -> Result<Value, Failure> {
		let requested: BTreeSet<_> = ids.iter().copied().collect();
		let retained: Vec<_> = self
			.rows
			.iter()
			.map(|row| row.id)
			.filter(|id| requested.contains(id))
			.collect();
		if retained.is_empty() {
			return Ok(json!({"ok": true, "acknowledged": 0}));
		}
		let mut bytes = serde_json::to_vec(&json!({"ack": retained}))?;
		bytes.push(b'\n');
		self.write(&bytes, MAX_BYTES)?;
		// Every requested identifier names a retained row, so removal reads the
		// request set directly instead of rebuilding a set from the filter.
		let removed = self.remove(&requested);
		Ok(json!({"ok": true, "acknowledged": removed}))
	}
	/// A roster or status read only needs the queue length and observation gap.
	pub fn health(&self) -> Value {
		json!({"remaining": self.rows.len(), "gap": self.gap})
	}
	/// Copy at most one page into the socket response. Identifiers survive
	/// acknowledgments and restart, so paging never depends on shifting offsets.
	/// The response owns its rows after the disk worker finishes this request.
	/// The journal's byte budget also bounds a page containing a single large row.
	pub fn pending(&self, after_id: u64) -> Value {
		let start = self.rows.partition_point(|row| row.id <= after_id);
		let end = (start + PAGE_ROWS).min(self.rows.len());
		json!({"ok": true, "pending": &self.rows[start..end], "more": end < self.rows.len(),
               "remaining": self.rows.len(), "gap": self.gap})
	}
	pub fn mark_gap(&mut self, cause: Failure) -> Result<(), Failure> {
		if self.gap.is_none() {
			self.gap = Some(cause);
		}
		let bytes = serde_json::to_vec(&self.gap)?;
		atomic::replace(&self.directory, "gap.json", [&bytes[..]]).map_err(write_failure)
	}
	pub fn resume(&mut self) -> Result<(), Failure> {
		if self.uncertain {
			return Err(Failure::uncertain("restart to reconcile the inbox before resuming"));
		}
		atomic::replace(&self.directory, "gap.json", [&b"null"[..]]).map_err(write_failure)?;
		self.gap = None;
		Ok(())
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	fn path() -> rooms_testing::scratch::Scratch {
		rooms_testing::scratch::Scratch::new("inbox")
	}
	#[test]
	fn journal_uncertainty_comes_from_the_write_outcome_not_its_rendered_class() {
		let path = path();
		let mut inbox = Inbox::open(path.to_path_buf()).unwrap();
		inbox.journal_failure(WriteFailure::Unchanged(storage::StorageError::Io(
			std::io::ErrorKind::PermissionDenied.into(),
		)));
		assert!(!inbox.uncertain);
		inbox.journal_failure(WriteFailure::Indeterminate(storage::StorageError::Io(
			std::io::ErrorKind::WriteZero.into(),
		)));
		assert!(inbox.uncertain);
		assert!(
			inbox
				.append(json!({"text":"cannot advance an uncertain journal"}))
				.is_err()
		);
		drop(inbox);
	}
	#[test]
	fn acknowledgement_journal_replays_without_reusing_identifiers() {
		let path = path();
		let mut inbox = Inbox::open(path.to_path_buf()).unwrap();
		inbox.append(json!({"text":"one"})).unwrap();
		inbox.append(json!({"text":"two"})).unwrap();
		let before = std::fs::metadata(path.join(NAME)).unwrap().len();
		inbox.acknowledge(&[2]).unwrap();
		assert!(
			std::fs::metadata(path.join(NAME)).unwrap().len() > before,
			"acknowledgement appends instead of rewriting retained events"
		);
		drop(inbox);
		let mut inbox = Inbox::open(path.to_path_buf()).unwrap();
		assert_eq!(inbox.pending(0)["pending"][0]["text"], "one");
		inbox.append(json!({"text":"three"})).unwrap();
		assert_eq!(inbox.pending(0)["pending"][1]["id"], 3);
		inbox.compact().unwrap();
		drop(inbox);
		let inbox = Inbox::open(path.to_path_buf()).unwrap();
		assert_eq!(inbox.pending(0)["remaining"], 2);
		drop(inbox);
	}
	#[test]
	fn a_journal_full_of_bytes_drops_its_oldest_rows_and_keeps_recording() {
		let path = path();
		let mut inbox = Inbox::open(path.to_path_buf()).unwrap();
		let large = json!({"text":"x".repeat(MAX_BYTES - ACK_RESERVE - 1024)});
		inbox.append(large.clone()).unwrap();
		// The large row leaves and one row counts it.
		assert_eq!(inbox.append(json!({"text":"k".repeat(2048)})).unwrap(), 3);
		let pending = inbox.pending(0);
		assert_eq!(pending["pending"][0], json!({"id": 2, "dropped": 1}));
		assert_eq!(pending["remaining"], 2);
		assert!(pending["gap"].is_null());
		// A count that leaves is carried by the count that follows it.
		assert_eq!(inbox.append(large).unwrap(), 5);
		assert_eq!(inbox.pending(0)["pending"][0], json!({"id": 4, "dropped": 2}));
		// An event no inbox can hold is counted and recording goes on.
		assert_eq!(inbox.append(json!({"text":"x".repeat(MAX_BYTES)})).unwrap(), 6);
		assert_eq!(inbox.append(json!({"text":"after"})).unwrap(), 7);
		let pending = inbox.pending(5);
		assert_eq!(
			pending["pending"],
			json!([{"id": 6, "dropped": 1}, {"id": 7, "text": "after"}])
		);
		drop(inbox);
		let inbox = Inbox::open(path.to_path_buf()).unwrap();
		assert_eq!(inbox.pending(5)["pending"][1]["text"], "after");
		drop(inbox);
	}
	#[test]
	fn a_journal_full_of_rows_drops_its_oldest_together_under_one_count() {
		let path = path();
		let mut inbox = Inbox::open(path.to_path_buf()).unwrap();
		for _ in 0..MAX_ROWS {
			inbox.append(json!({"n": 0})).unwrap();
		}
		let last = inbox.append(json!({"text":"newest"})).unwrap();
		let pending = inbox.pending(0);
		assert_eq!(pending["remaining"], MAX_ROWS - DROP_ROWS + 2);
		assert_eq!(pending["pending"][0]["id"], DROP_ROWS + 1);
		assert!(pending["gap"].is_null());
		assert_eq!(
			inbox.pending(last - 2)["pending"],
			json!([{"id": last - 1, "dropped": DROP_ROWS}, {"id": last, "text": "newest"}])
		);
		drop(inbox);
		let inbox = Inbox::open(path.to_path_buf()).unwrap();
		assert_eq!(inbox.pending(0)["remaining"], MAX_ROWS - DROP_ROWS + 2);
		drop(inbox);
	}
	#[test]
	fn unclean_shutdown_keeps_a_gap_until_explicit_resume() {
		let path = path();
		let inbox = Inbox::open(path.to_path_buf()).unwrap();
		inbox.begin().unwrap();
		drop(inbox);
		let mut inbox = Inbox::open(path.to_path_buf()).unwrap();
		assert_eq!(inbox.pending(0)["gap"]["class"], "uncertain");
		assert!(inbox.append(json!({"text":"not silently resumed"})).is_err());
		inbox.resume().unwrap();
		inbox.close().unwrap();
		drop(inbox);
		let inbox = Inbox::open(path.to_path_buf()).unwrap();
		assert!(inbox.pending(0)["gap"].is_null());
		drop(inbox);
	}
}
