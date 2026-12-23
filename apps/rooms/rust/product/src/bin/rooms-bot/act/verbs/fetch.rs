//! `fetch` saves one file of an earlier line of the turn's conversation. The
//! bot saves only the files of the messages a turn answers, and removes them
//! with that turn, so an agent that needs another file asks for it here.
use super::super::{Budget, Turn, failure, required, with_view};
use crate::bot::{
	classify::ContextLine,
	context::{self, MAX_LINES},
	error::Error,
	inbox::{self, Filled, Held, Unsaved},
	request::Request,
	rooms::{Attachment, captp::Live},
	store,
};
use rooms_application::failure::FailureCode;
use rooms_services::session::{attached::Error as ViewError, control::Failure};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};

const LINE: &str = "line";
const INDEX: &str = "index";
pub const FETCH: &[&str] = &[LINE, INDEX];

/// What a refusal of a line or an index tells the agent to do.
const FROM_PROMPT: &str = "Use a `line` and `index` from the prompt";

/// Save the file the request names in the turn's inbox and print its path,
/// which is absolute because a shell command may run in any directory. It
/// sends nothing and takes no place.
pub async fn fetch(request: &Request, turn: &Turn) -> Result<Value, Error> {
	turn.begin()?;
	turn.require_running()?;
	let root = store::directory(&turn.bot)?;
	let recent = context::fetchable(&root, &turn.data_stem())?;
	let file = chosen(request, &recent)?;
	with_view(turn, |live| async move {
		let saved = saved(&live, turn, &root, file).await?;
		Ok(json!({"ok": true, "saved": saved.display().to_string(),
			"name": file.name, "mime": file.mime, "size": file.size}))
	})
	.await
}

/// The file the request names among the recent lines the bot keeps in this
/// conversation.
fn chosen<'a>(request: &Request, recent: &'a [ContextLine]) -> Result<&'a Attachment, Error> {
	let id = required(request, LINE)?;
	// An id can come again (a direct conversation's session restarts, a room reopens), and a prompt shows the newest.
	let newest = recent.iter().filter(|line| line.line == id).max_by_key(|line| line.seq);
	let line = newest.ok_or_else(|| {
		Error::Usage(format!(
			"the bot does not keep line {id:?} of this conversation, or no longer does. It keeps the newest \
			 {MAX_LINES} requests it took and the newest {MAX_LINES} lines that did not address it. {FROM_PROMPT}"
		))
	})?;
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

/// Save `file` after what the turn's inbox holds, and say where. The end of
/// the verb's budget stops the fetch, which then removes what it wrote.
async fn saved(live: &Live, turn: &Turn, root: &Path, file: &Attachment) -> Result<PathBuf, Error> {
	let managed = store::work_dir(root, &turn.data_stem());
	let (_held, mut filled) = entered(turn, root, &managed).await?;
	let fetch = async |destination: &Path| {
		let fetched = live.view.fetch(file, destination, turn.budget.main_ends()).await;
		fetched.map(drop)
	};
	match filled.save(&managed, turn.id, file, fetch).await {
		Ok(place) => Ok(managed.join(place)),
		Err(Unsaved::Refused(limit)) => {
			let told = format!("{} was not saved: {limit}", file.name);
			Err(failure::refused(&limit.explained(told)))
		}
		Err(Unsaved::Unfetched(cause)) => Err(unfetched(&cause, &turn.budget)),
	}
}

/// Hold the turn's inbox under `managed` and see how full it is. The turn may
/// have ended while this waited, and its inbox is then not made again.
async fn entered(turn: &Turn, root: &Path, managed: &Path) -> Result<(Held, Filled), Error> {
	let held = match inbox::hold(root, turn.id, turn.budget.main_ends()).await {
		Ok(Some(held)) => held,
		Ok(None) if turn.budget.is_curtailed() => return Err(unfetched(&ViewError::Cancelled, &turn.budget)),
		Ok(None) => return Err(failure::refused(&inbox::outwaited())),
		Err(reason) => return Err(failure::refused(&reason)),
	};
	turn.require_running()?;
	let filled = inbox::kept_inbox(managed, turn.id).map_err(|reason| failure::refused(&reason))?;
	Ok((held, filled))
}

/// A failed fetch, in words for the agent where the session's own do not say
/// what became of the file or what to do. The end of `budget` stopped a fetch
/// that was cancelled, and the session's words are for a client's own stop.
fn unfetched(cause: &ViewError, budget: &Budget) -> Error {
	let told = match cause {
		ViewError::Cancelled if !budget.is_curtailed() => return failure::fetch_spent(),
		ViewError::Peer(peer) if peer.failure_code() == Some(FailureCode::ActivityCursorStale) => {
			"the bot's session restarted since this file was posted. Ask for it to be posted again"
		}
		// The session answers this for a file it let go, and so does a room.
		ViewError::Peer(peer) if peer.failure_code() == Some(FailureCode::BlobExpired) => {
			"this file is no longer held. Ask for it to be posted again"
		}
		cause => return failure::call(cause),
	};
	failure::refused(&Failure::from(cause).explained(told))
}

#[cfg(test)]
mod tests;
