//! `fetch` saves one file of an earlier line that did not address the bot. The
//! bot saves only the files of the lines that ask it for something, so the
//! prompt lists an earlier line's files and the agent asks for one it needs.
use super::super::{Turn, failure, required, with_view};
use crate::bot::{
	classify::ContextLine,
	context,
	error::Error,
	inbox::{self, Filled},
	request::Request,
	rooms::{Attachment, captp::Live},
	store,
};
use rooms_application::failure::Retry;
use rooms_services::session::{attached::Error as ViewError, control::Failure};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};

const LINE: &str = "line";
const INDEX: &str = "index";
pub const FETCH: &[&str] = &[LINE, INDEX];

/// What a refusal of a line or an index tells the agent to do.
const FROM_PROMPT: &str = "Use a `line` and `index` from the earlier lines in your prompt";

/// Save the file the request names in the turn's inbox and print the path the
/// agent reads it at. It sends nothing and takes no place.
pub async fn fetch(request: &Request, turn: &Turn) -> Result<Value, Error> {
	turn.begin()?;
	turn.require_running()?;
	let root = store::directory(&turn.bot)?;
	let stem = turn.data_stem();
	let earlier = context::lines_unleased(&root, &stem)?;
	let file = chosen(request, &earlier)?;
	let managed = store::work_dir(&root, &stem);
	let reach = inbox::reach(&root, turn.shared_route.is_some(), &turn.working_directory()?, &managed);
	with_view(turn, |live| async move {
		let place = saved(&live, turn, &managed, file).await?;
		let shown = if reach.is_some() { managed.join(place) } else { place };
		Ok(json!({"ok": true, "saved": shown.display().to_string(),
			"name": file.name, "mime": file.mime, "size": file.size}))
	})
	.await
}

/// The file the request names among the lines the bot keeps from before this
/// turn in its conversation.
fn chosen<'a>(request: &Request, earlier: &'a [ContextLine]) -> Result<&'a Attachment, Error> {
	let id = required(request, LINE)?;
	let line = earlier
		.iter()
		.find(|line| line.line == id)
		.ok_or_else(|| Error::Usage(format!("{id:?} is no earlier line the bot keeps here. {FROM_PROMPT}")))?;
	match (request.single(INDEX)?, line.files.as_slice()) {
		(_, []) => Err(Error::Usage(format!("line {id:?} has no files. {FROM_PROMPT}"))),
		(None, [only]) => Ok(only),
		(None, several) => Err(Error::Usage(format!(
			"line {id:?} has several files, so --index is required. Its files have index {}",
			indexes(several)
		))),
		(Some(index), files) => files
			.iter()
			.find(|file| file.index.to_string() == index)
			.ok_or_else(|| {
				Error::Usage(format!(
					"line {id:?} has no file with index {index:?}. Its files have index {}. {FROM_PROMPT}",
					indexes(files)
				))
			}),
	}
}

fn indexes(files: &[Attachment]) -> String {
	files
		.iter()
		.map(|file| file.index.to_string())
		.collect::<Vec<_>>()
		.join(", ")
}

/// Save `file` after what the turn's inbox under `managed` holds, and say
/// where. The end of the verb's budget stops the fetch, which then removes
/// what it wrote.
async fn saved(live: &Live, turn: &Turn, managed: &Path, file: &Attachment) -> Result<PathBuf, Error> {
	let unsaved = |reason: String| {
		failure::refused(&Failure::new(
			"refused",
			Retry::AfterStateChange,
			format!("{} was not saved: {reason}", file.name),
		))
	};
	let mut filled: Filled = inbox::kept_inbox(managed, turn.id).map_err(unsaved)?;
	let mut place = filled.next(turn.id, file).map_err(unsaved)?;
	loop {
		let destination = managed.join(&place);
		let Err(cause) = live.view.fetch(file, &destination, turn.budget.main_ends()).await else {
			return Ok(place);
		};
		let next = match cause {
			ViewError::Exists(_) => filled.past(managed, turn.id, file, &place).map_err(unsaved)?,
			_ => None,
		};
		place = next.ok_or_else(|| failure::fetch(&cause))?;
	}
}

#[cfg(test)]
mod tests;
