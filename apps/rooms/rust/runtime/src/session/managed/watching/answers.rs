//! A person's acts on rows and on failed leaves, from the moment the
//! supervision loop takes them until each is answered. Each act takes the
//! next generation of one counter the session keeps. Every report carries
//! the latest generation answered for each row and each leave, so a page
//! that reads only the newest report still finds its answer. A leave has its
//! own id, apart from any row's, so a row's act and a leave's act never
//! share an answer.
use super::{MembershipReport, Result};
use crate::Error;
use rooms_application::content::session::workspace::{MAX_CONVERSATIONS, MAX_DIRECTORIES};
use std::{
	cell::{Cell, RefCell},
	collections::BTreeMap,
};

/// The most rows a workspace holds. The acts waiting and the answers each
/// report carries are bounded at that many rows and as many leaves.
const ROWS: usize = MAX_CONVERSATIONS + MAX_DIRECTORIES;
const NAMED: usize = 2 * ROWS;

/// What the person asked.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(in crate::session::managed) enum Asked {
	/// Try a row's failed membership again.
	Retry,
	/// The person changed the row and waits for its membership to settle.
	/// Nothing is retried for it.
	Change,
	/// Try a failed leave again.
	RetryLeave,
	/// Give up a failed leave, so it is not tried again and reports nothing.
	DismissLeave,
}
impl Asked {
	pub(in crate::session::managed) fn of(self) -> Of {
		match self {
			Self::Retry | Self::Change => Of::Row,
			Self::RetryLeave | Self::DismissLeave => Of::Leave,
		}
	}
}
/// Which ids an act's id is among.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub(in crate::session::managed) enum Of {
	/// A row the saved intent holds.
	Row,
	/// A leave the session's leaving set holds.
	Leave,
}
pub(super) type Named = (Of, String);

/// The acts on one row or leave the loop has not taken yet.
#[derive(Clone, Copy)]
pub(super) struct Act {
	pub(super) generation: u64,
	pub(super) retry: bool,
	pub(super) change: bool,
	pub(super) dismiss: bool,
}

/// The acts the session has taken from the person and not handed to the
/// loop yet.
#[derive(Default)]
pub(super) struct Acts {
	acted: Cell<u64>,
	waiting: RefCell<BTreeMap<Named, Act>>,
}
impl Acts {
	/// Take an act on `id`. Answers its generation.
	pub(super) fn take(&self, id: &str, asked: Asked) -> Result<u64> {
		let mut waiting = self.waiting.borrow_mut();
		let named = (asked.of(), id.to_owned());
		if !waiting.contains_key(&named) && waiting.len() == NAMED {
			return Err(Error::exhausted("membership acts exceed the workspace row bound"));
		}
		let generation = self
			.acted
			.get()
			.checked_add(1)
			.ok_or_else(|| Error::exhausted("membership act generations exhausted"))?;
		self.acted.set(generation);
		let act = waiting.entry(named).or_insert(Act {
			generation,
			retry: false,
			change: false,
			dismiss: false,
		});
		act.generation = generation;
		act.retry |= matches!(asked, Asked::Retry | Asked::RetryLeave);
		act.change |= asked == Asked::Change;
		act.dismiss |= asked == Asked::DismissLeave;
		Ok(generation)
	}
	pub(super) fn drain(&self) -> BTreeMap<Named, Act> {
		self.waiting.take()
	}
}

/// The acts the loop owes an answer, and the answers it has given.
#[derive(Default)]
pub(super) struct Answers {
	owed: BTreeMap<Named, u64>,
	answered: BTreeMap<Named, u64>,
}
impl Answers {
	/// Owe `named` the answer to the act of `generation`.
	pub(super) fn owe(&mut self, named: Named, generation: u64) {
		let owed = self.owed.entry(named).or_default();
		*owed = (*owed).max(generation);
	}
	/// Answer `named` at `generation` now.
	pub(super) fn answer_at(&mut self, named: Named, generation: u64) {
		let answered = self.answered.entry(named).or_default();
		*answered = (*answered).max(generation);
		// Bounded by evicting the oldest answer. Every report since carried it.
		if self.answered.len() > NAMED
			&& let Some(oldest) = self
				.answered
				.iter()
				.min_by_key(|(_, generation)| **generation)
				.map(|(named, _)| named.clone())
		{
			self.answered.remove(&oldest);
		}
	}
	/// Answer what row `id` is owed, if anything.
	pub(super) fn answer_row(&mut self, id: &str) -> bool {
		let named = (Of::Row, id.to_owned());
		match self.owed.remove(&named) {
			Some(generation) => {
				self.answer_at(named, generation);
				true
			}
			None => false,
		}
	}
	/// Answer every act owed except those `waits` still holds.
	pub(super) fn answer_all(&mut self, waits: impl Fn(Of, &str) -> bool) {
		let owed = std::mem::take(&mut self.owed);
		for ((of, id), generation) in owed {
			if waits(of, &id) {
				self.owed.insert((of, id), generation);
			} else {
				self.answer_at((of, id), generation);
			}
		}
	}
	/// The rows owed an answer, which the pass settles first.
	pub(super) fn owed_rows(&self) -> Vec<String> {
		ids(&self.owed, Of::Row).map(|(id, _)| id).collect()
	}
	/// Put this state on `report`, as every report carries it.
	pub(super) fn stamp(&self, report: &mut MembershipReport) {
		report.answered = ids(&self.answered, Of::Row).collect();
		report.retrying = self.owed_rows();
		report.leaves_answered = ids(&self.answered, Of::Leave).collect();
		report.leaves_retrying = ids(&self.owed, Of::Leave).map(|(id, _)| id).collect();
	}
}
/// The ids among `of` that `held` holds, with each one's generation.
fn ids(held: &BTreeMap<Named, u64>, of: Of) -> impl Iterator<Item = (String, u64)> + '_ {
	held.iter()
		.filter(move |((named, _), _)| *named == of)
		.map(|((_, id), generation)| (id.clone(), *generation))
}
