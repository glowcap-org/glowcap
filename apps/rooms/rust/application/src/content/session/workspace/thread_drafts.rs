//! The drafts a member keeps in a room's threads: one per thread, beside the
//! room's own draft and under the same limit. An empty draft is no entry, and
//! a room keeps one for each thread it can hold open.
use super::{Field, Room};
use crate::{
	fields::{List, Text},
	room::{
		place::{ThreadWord, WORD_CHARS},
		threads::MAX_OPEN,
	},
};
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ThreadDraft {
	pub word: Text<WORD_CHARS, true>,
	pub draft: Field,
}

pub type ThreadDrafts = List<ThreadDraft, MAX_OPEN>;

/// A room that keeps a draft for every thread it can hold open has no room
/// for one more.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Full;

impl Room {
	/// Keep `draft` as the draft of the thread `word`, or let it go when it is
	/// empty.
	pub fn set_thread_draft(&mut self, word: ThreadWord, draft: Field) -> Result<(), Full> {
		let word = Text::new(alloc::format!("{word}").into()).ok_or(Full)?;
		let at = self.thread_drafts.as_slice().iter().position(|kept| kept.word == word);
		let empty = draft.text().utf16().next().is_none();
		match (at, empty) {
			(Some(at), true) => {
				self.thread_drafts.remove(at);
			}
			(Some(at), false) => self.thread_drafts.as_mut_slice()[at].draft = draft,
			(None, true) => {}
			(None, false) => self
				.thread_drafts
				.try_push(ThreadDraft { word, draft })
				.map_err(|_| Full)?,
		}
		Ok(())
	}
}
