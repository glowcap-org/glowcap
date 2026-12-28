//! Named checkpoints travel by handle while the bot uses the Rooms access
//! under which they were saved. A checkpoint stays until a turn finishes it,
//! and the table's byte limit refuses a new one when none has room.
use super::{error::Error, ledger::TurnId, request::Request, table::Table};
use rooms_application::{fields::lower_hex, text::is_control_or_direction};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{collections::BTreeMap, path::Path};

pub const MAX_TEXT_BYTES: usize = 4096;
const MAX_LABEL_BYTES: usize = 128;
const HANDLE_PREFIX: &str = "task_";

#[derive(Clone, Serialize, Deserialize)]
struct Checkpoint {
	label: String,
	revision: u64,
	text: String,
}

#[derive(Serialize, Deserialize)]
struct Granted {
	grant: String,
	creation: String,
	checkpoint: Checkpoint,
}

#[derive(Default, Serialize, Deserialize)]
struct Checkpoints(BTreeMap<String, Granted>);

impl Table for Checkpoints {
	const DIRECTORY: &'static str = "task-checkpoints";
	const FILE: &'static str = "handles.json";
	const MAX_BYTES: usize = 1024 * 1024;

	fn valid(&self) -> bool {
		self.0.iter().all(|(handle, saved)| {
			valid_handle(handle)
				&& is_hex(&saved.grant, 64)
				&& is_hex(&saved.creation, 64)
				&& valid_label(&saved.checkpoint.label)
				&& saved.checkpoint.revision != 0
				&& valid_text(&saved.checkpoint.text)
		})
	}
}

fn is_hex(text: &str, len: usize) -> bool {
	text.len() == len
		&& text
			.bytes()
			.all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

fn valid_handle(handle: &str) -> bool {
	handle
		.strip_prefix(HANDLE_PREFIX)
		.is_some_and(|token| is_hex(token, 32))
}

fn valid_label(label: &str) -> bool {
	label.len() <= MAX_LABEL_BYTES && !label.trim().is_empty() && !label.chars().any(is_control_or_direction)
}

fn valid_text(text: &str) -> bool {
	text.len() <= MAX_TEXT_BYTES && !text.trim().is_empty()
}

fn check_text(text: &str) -> Result<(), Error> {
	if !valid_text(text) {
		return Err(Error::Usage(format!(
			"checkpoint text must have 1 to {MAX_TEXT_BYTES} UTF-8 bytes and contain text"
		)));
	}
	Ok(())
}

fn new_handle() -> Result<String, Error> {
	Ok(format!("{HANDLE_PREFIX}{}", super::nonce::hex()?))
}

fn unavailable() -> Error {
	Error::Usage("this task checkpoint is unavailable under the current Rooms access".into())
}

fn create(
	root: &Path,
	id: TurnId,
	label: &str,
	text: &str,
	authorize: impl FnOnce(Option<&str>) -> Result<String, Error>,
) -> Result<Value, Error> {
	if !valid_label(label) {
		return Err(Error::Usage(format!(
			"use a task label of 1 to {MAX_LABEL_BYTES} UTF-8 bytes on one line"
		)));
	}
	check_text(text)?;
	let mut digest = Sha256::new();
	digest.update(id.0.to_be_bytes());
	digest.update(label.as_bytes());
	// Labels contain no control characters, so the separator cannot appear in one.
	digest.update([0]);
	digest.update(text.as_bytes());
	let creation = lower_hex(&digest.finalize());
	let checkpoint = Checkpoint {
		label: label.into(),
		revision: 1,
		text: text.into(),
	};
	Checkpoints::edit(root, |table| {
		let grant = authorize(None)?;
		if let Some((handle, _)) = table
			.0
			.iter()
			.find(|(_, saved)| saved.grant == grant && saved.creation == creation)
		{
			return Ok((json!({"handle": handle, "checkpoint": checkpoint}), false));
		}
		let handle = new_handle()?;
		match table.0.entry(handle.clone()) {
			std::collections::btree_map::Entry::Vacant(entry) => {
				let result = json!({"handle": handle, "checkpoint": checkpoint});
				entry.insert(Granted {
					grant,
					creation,
					checkpoint,
				});
				Ok((result, true))
			}
			std::collections::btree_map::Entry::Occupied(_) => {
				Err(Error::Entropy("the task handle generator repeated a handle".into()))
			}
		}
	})
}

fn revision(text: &str) -> Result<u64, Error> {
	text.parse()
		.map_err(|_| Error::Usage("--revision must be a whole revision number".into()))
}

fn stale(held: u64, expected: u64) -> Error {
	Error::Usage(format!(
		"the task is at checkpoint revision {held}, not {expected}. Read the checkpoint before changing it"
	))
}

/// Remove the checkpoint a finished task no longer needs, which frees its
/// room in the table. The revision shows the caller read what it removes.
fn finish(
	root: &Path,
	handle: &str,
	expected: &str,
	authorize: impl FnOnce(Option<&str>) -> Result<String, Error>,
) -> Result<Value, Error> {
	if !valid_handle(handle) {
		return Err(unavailable());
	}
	let expected = revision(expected)?;
	Checkpoints::edit(root, |table| {
		let grant = authorize(Some(handle))?;
		let held = table
			.0
			.get(handle)
			.filter(|saved| saved.grant == grant)
			.ok_or_else(unavailable)?
			.checkpoint
			.revision;
		if held != expected {
			return Err(stale(held, expected));
		}
		table.0.remove(handle);
		Ok((json!({"finished": handle}), true))
	})
}

fn use_handle(
	root: &Path,
	handle: &str,
	update: Option<(&str, &str)>,
	authorize: impl FnOnce(Option<&str>) -> Result<String, Error>,
) -> Result<Value, Error> {
	if !valid_handle(handle) {
		return Err(unavailable());
	}
	let update = update
		.map(|(expected, text)| {
			check_text(text)?;
			let expected = revision(expected)?;
			let next = expected
				.checked_add(1)
				.ok_or_else(|| Error::Usage("the task checkpoint has no more revisions".into()))?;
			Ok::<_, Error>((expected, next, text))
		})
		.transpose()?;

	Checkpoints::edit(root, |table| {
		let grant = authorize(Some(handle))?;
		let saved = table
			.0
			.get_mut(handle)
			.filter(|saved| saved.grant == grant)
			.ok_or_else(unavailable)?;
		let checkpoint = &mut saved.checkpoint;
		let changed = match update {
			None => false,
			Some((expected, next, text)) if checkpoint.revision == expected => {
				checkpoint.revision = next;
				checkpoint.text = text.into();
				true
			}
			Some((_, next, text)) if checkpoint.revision == next && checkpoint.text == text => false,
			Some((expected, _, _)) => return Err(stale(checkpoint.revision, expected)),
		};
		Ok((json!({"checkpoint": checkpoint}), changed))
	})
}

pub fn run(
	root: &Path,
	id: TurnId,
	request: &Request,
	authorize: impl FnOnce(Option<&str>) -> Result<String, Error>,
) -> Result<Value, Error> {
	match (
		request.single("label")?,
		request.single("handle")?,
		request.single("revision")?,
		request.single("text")?,
	) {
		(Some(label), None, None, Some(text)) => create(root, id, label, text, authorize),
		(None, Some(handle), None, None) => use_handle(root, handle, None, authorize),
		(None, Some(handle), Some(revision), Some(text)) => use_handle(root, handle, Some((revision, text)), authorize),
		(None, Some(handle), Some(revision), None) => finish(root, handle, revision, authorize),
		_ => Err(Error::Usage(
			"create with --label and --text, read with --handle, update with --handle, --revision, and --text, or finish with --handle and --revision"
				.into(),
		)),
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use rooms_testing::scratch::Scratch;

	#[test]
	fn replaying_creation_returns_its_handle_and_leaves_updates_intact() {
		let root = Scratch::create("task-create-replay");
		let grant = |_: Option<&str>| Ok("a".repeat(64));
		let id = TurnId(1);
		let created = create(&root, id, "Release", "Draft", grant).unwrap();
		let handle = created["handle"].as_str().unwrap();
		let updated = use_handle(&root, handle, Some(("1", "Reviewed")), grant).unwrap();
		assert_eq!(create(&root, id, "Release", "Draft", grant).unwrap(), created);
		assert_eq!(use_handle(&root, handle, None, grant).unwrap(), updated);

		let next = create(&root, TurnId(2), "Release", "Draft", grant).unwrap();
		let changed = create(&root, id, "Release", "New draft", grant).unwrap();
		let replacement = create(&root, id, "Release", "Draft", |_| Ok("b".repeat(64))).unwrap();
		for other in [next, changed, replacement] {
			assert_ne!(other["handle"], handle);
		}
	}

	#[test]
	fn finishing_removes_the_row_only_at_the_revision_read_under_its_access() {
		let root = Scratch::create("task-finish");
		let grant = |_: Option<&str>| Ok("a".repeat(64));
		let other = |_: Option<&str>| Ok("b".repeat(64));
		let created = create(&root, TurnId(1), "Release", "Draft", grant).unwrap();
		let handle = created["handle"].as_str().unwrap();
		let kept = create(&root, TurnId(2), "Notes", "Kept", grant).unwrap();
		use_handle(&root, handle, Some(("1", "Reviewed")), grant).unwrap();

		let stale = finish(&root, handle, "1", grant).unwrap_err().to_string();
		assert!(stale.contains("revision 2, not 1"), "{stale}");
		assert!(finish(&root, handle, "2", other).is_err());
		assert!(finish(&root, handle, "two", grant).is_err());
		assert_eq!(Checkpoints::read(&root).unwrap().0.len(), 2);

		assert_eq!(finish(&root, handle, "2", grant).unwrap(), json!({"finished": handle}));
		let table = Checkpoints::read(&root).unwrap();
		assert_eq!(table.0.keys().collect::<Vec<_>>(), [kept["handle"].as_str().unwrap()]);
		assert!(use_handle(&root, handle, None, grant).is_err());
		assert!(finish(&root, handle, "2", grant).is_err());
	}
}
