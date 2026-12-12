//! Named checkpoints intentionally shared across this bot's conversations.
//! The bot's table owns their revisions and persists independently of a
//! harness session, its working directory, and its conversation history.
use super::{
	error::Error,
	request::{self, Request},
	table::Table,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{collections::BTreeMap, path::Path};

pub const MAX_TEXT_BYTES: usize = 4096;

#[derive(Clone, Serialize, Deserialize)]
struct Checkpoint {
	revision: u64,
	text: String,
}

#[derive(Default, Serialize, Deserialize)]
struct Checkpoints(BTreeMap<String, Checkpoint>);

impl Table for Checkpoints {
	const DIRECTORY: &'static str = "task-checkpoints";
	const FILE: &'static str = "checkpoints.json";
	const MAX_BYTES: usize = 1024 * 1024;

	fn valid(&self) -> bool {
		self.0
			.iter()
			.all(|(id, saved)| request::valid_id("task", id).is_ok() && saved.revision != 0 && valid_text(&saved.text))
	}
}

fn valid_text(text: &str) -> bool {
	text.len() <= MAX_TEXT_BYTES && !text.trim().is_empty()
}

fn save(
	root: &Path,
	id: &str,
	expected: u64,
	text: &str,
	require_running: impl FnOnce() -> Result<(), Error>,
) -> Result<Checkpoint, Error> {
	if !valid_text(text) {
		return Err(Error::Usage(format!(
			"checkpoint text must have 1 to {MAX_TEXT_BYTES} UTF-8 bytes and contain text"
		)));
	}
	let revision = expected
		.checked_add(1)
		.ok_or_else(|| Error::Usage("the task checkpoint has no more revisions".into()))?;
	Checkpoints::edit(root, |table| {
		require_running()?;
		let actual = table.0.get(id).map_or(0, |saved| saved.revision);
		if actual == expected {
			let saved = Checkpoint {
				revision,
				text: text.to_owned(),
			};
			table.0.insert(id.to_owned(), saved.clone());
			return Ok((saved, true));
		}
		if let Some(saved) = table
			.0
			.get(id)
			.filter(|saved| saved.revision == revision && saved.text == text)
		{
			return Ok((saved.clone(), false));
		}
		Err(Error::Usage(format!(
			"task {id} has checkpoint revision {actual}, not {expected}. Read the checkpoint before updating it"
		)))
	})
}

pub fn run(
	root: &Path,
	request: &Request,
	require_running: impl FnOnce() -> Result<(), Error>,
) -> Result<Value, Error> {
	let id = request.single("id")?.unwrap_or_default();
	request::valid_id("task", id)?;
	let checkpoint = match (request.single("revision")?, request.single("text")?) {
		(None, None) => {
			require_running()?;
			Checkpoints::confirmed(root)?.0.remove(id)
		}
		(Some(expected), Some(text)) => {
			let expected = expected
				.parse::<u64>()
				.map_err(|_| Error::Usage("--revision must be a whole revision number".into()))?;
			Some(save(root, id, expected, text, require_running)?)
		}
		_ => {
			return Err(Error::Usage(
				"pass --revision and --text together to save a task checkpoint".into(),
			));
		}
	};
	Ok(json!({"id": id, "checkpoint": checkpoint}))
}
