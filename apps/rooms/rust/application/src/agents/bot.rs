//! The bot kind: the turns one bot has open, which its operator follows
//! through one link to reach each turn at operate (ADR-0078). It holds the
//! bot's name and links each open turn's transcript, oldest first. A turn
//! leaves the list when it closes, and the list ends with the bot's
//! process. The bot itself holds no control: what a reader may do lives in
//! each turn.
use crate::{
	live::{
		Follow, Held, Linked, Live, Numbers,
		plain::{self, JSON_COST, MAX_TITLE_BYTES, NotPlain},
		transcript,
	},
	word::{MAX_WORD_BYTES, Word},
};
use alloc::{string::String, vec::Vec};
use serde::{Deserialize, Serialize};

#[cfg(test)]
mod tests;

/// The word a link names a bot by.
pub const KIND: &str = "bot";
/// The most turns a bot lists, as many as it holds open at once.
pub const MAX_TURNS: usize = 16;

const FRAME_BYTES: usize = 64;
const TURN_BYTES: usize = JSON_COST * MAX_WORD_BYTES + FRAME_BYTES;
/// The most bytes one send of a bot takes: a whole snapshot with every turn
/// listed. A change is one part of it, which is less.
const MAX_SENT_BYTES: usize = JSON_COST * MAX_TITLE_BYTES + MAX_TURNS * TURN_BYTES + 3 * FRAME_BYTES;
/// The most bytes one change takes: one turn, which every other change fits
/// within.
const MAX_CHANGE_BYTES: usize = TURN_BYTES + FRAME_BYTES;

/// Why a bot refuses a change or a state.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
	/// The bot's list ended, and an ended list takes no change.
	Ended,
	/// The change would end the list with the word for one still open.
	Open,
	/// The name is not one line of plain text.
	Text,
	/// The name is empty or past its bound, or the list past its count.
	Size,
	/// A turn links no transcript, or one the bot already lists.
	Turn,
	/// The bot lists no turn by that number.
	Done,
}
impl From<NotPlain> for Refusal {
	fn from(not: NotPlain) -> Self {
		match not {
			NotPlain::Size => Self::Size,
			NotPlain::Text => Self::Text,
		}
	}
}
impl core::fmt::Display for Refusal {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		f.write_str(match self {
			Self::Ended => "the bot's list of turns has ended",
			Self::Open => "a bot's list ends with how it ended",
			Self::Text => "a bot's name is one line of plain text",
			Self::Size => "a bot's name is empty or too long, or it lists too many turns",
			Self::Turn => "a bot lists each open turn's transcript once",
			Self::Done => "the bot lists no such turn",
		})
	}
}
impl core::error::Error for Refusal {}
impl From<Refusal> for String {
	fn from(refusal: Refusal) -> Self {
		alloc::format!("{refusal}")
	}
}

/// Whether the bot's process is running. Closed is the bot stopping, and
/// lost is the session's word for a process that went away.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Status {
	Open,
	Closed,
	Lost,
}

/// One bot's open turns.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Bot {
	/// The bot's name in Rooms.
	name: String,
	/// Its open turns, oldest first.
	turns: Vec<Linked>,
	status: Status,
}

/// One change to a bot.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Change {
	/// A turn it opened, listed after the others.
	Turn(Linked),
	/// The turn the number links closed.
	Done(Held),
	/// The bot's process ended, and its list with it.
	End(Status),
}

impl Bot {
	/// A running bot named `name` with no turn open.
	pub fn new(name: String) -> Result<Self, Refusal> {
		let bot = Self {
			name,
			turns: Vec::new(),
			status: Status::Open,
		};
		bot.check()?;
		Ok(bot)
	}
	pub fn name(&self) -> &str {
		&self.name
	}
	pub fn turns(&self) -> &[Linked] {
		&self.turns
	}
	pub fn status(&self) -> Status {
		self.status
	}

	fn check(&self) -> Result<(), Refusal> {
		if self.name.trim().is_empty() {
			return Err(Refusal::Size);
		}
		plain::check(&self.name, MAX_TITLE_BYTES)?;
		if self.turns.len() > MAX_TURNS {
			return Err(Refusal::Size);
		}
		for (at, turn) in self.turns.iter().enumerate() {
			Self::check_turn(&self.turns[..at], turn)?;
		}
		if self.status != Status::Open && !self.turns.is_empty() {
			return Err(Refusal::Ended);
		}
		Ok(())
	}

	/// Whether `turn` links a transcript none of `before` does.
	fn check_turn(before: &[Linked], turn: &Linked) -> Result<(), Refusal> {
		let listed = before.iter().any(|other| other.reference == turn.reference);
		if turn.kind.as_str() != transcript::KIND || listed {
			return Err(Refusal::Turn);
		}
		Ok(())
	}

	/// Everything a change must meet. No change makes room for another: an
	/// open turn is never let go to list a newer one.
	fn need(&self, change: &Change) -> Result<(), Refusal> {
		if self.status != Status::Open {
			return Err(Refusal::Ended);
		}
		match change {
			Change::Turn(_) if self.turns.len() == MAX_TURNS => Err(Refusal::Size),
			Change::Turn(turn) => Self::check_turn(&self.turns, turn),
			Change::Done(held) if !self.turns.iter().any(|turn| turn.reference == *held) => Err(Refusal::Done),
			Change::End(Status::Open) => Err(Refusal::Open),
			Change::Done(_) | Change::End(_) => Ok(()),
		}
	}

	fn apply_change(&mut self, change: Change) -> Result<(), Refusal> {
		self.need(&change)?;
		match change {
			Change::Turn(turn) => self.turns.push(turn),
			Change::Done(held) => self.turns.retain(|turn| turn.reference != held),
			Change::End(status) => {
				self.status = status;
				self.turns.clear();
			}
		}
		Ok(())
	}
}

impl Live for Bot {
	const KIND: &'static str = KIND;
	const MAX_SENT_BYTES: usize = MAX_SENT_BYTES;
	const MAX_CHANGE_BYTES: usize = MAX_CHANGE_BYTES;
	type Change = Change;
	type Refusal = Refusal;

	fn check(&self) -> Result<(), Refusal> {
		Bot::check(self)
	}
	fn apply(&mut self, change: Change) -> Result<(), Refusal> {
		self.apply_change(change)
	}
	fn fit(&self, change: &Change) -> Result<Vec<Change>, Refusal> {
		self.need(change)?;
		Ok(Vec::new())
	}
	fn lost(&self) -> Option<Change> {
		(self.status == Status::Open).then_some(Change::End(Status::Lost))
	}
	fn child_kind(&self, number: crate::live::Held) -> Option<&Word> {
		self.turns
			.iter()
			.find(|link| link.reference == number)
			.map(|link| &link.kind)
	}
	fn shown_reference(&self, _share: &crate::live::Share, number: Held) -> Option<crate::live::ShownReference<'_>> {
		self.child_kind(number).map(crate::live::ShownReference::Child)
	}
	fn changes_references(change: &Change) -> bool {
		matches!(change, Change::Turn(_) | Change::Done(_) | Change::End(_))
	}

	fn held(&self, out: &mut Numbers) {
		out.linked.extend(self.turns.iter().map(|turn| turn.reference));
	}
	fn change_held(change: &Change, out: &mut Numbers) {
		match change {
			Change::Turn(turn) => out.linked.push(turn.reference),
			Change::Done(_) | Change::End(_) => {}
		}
	}

	/// Every follower sees the whole list: it names only the turns, and each
	/// turn shows itself as the follower's share shows it.
	fn shown(&self, _: &Follow) -> Self {
		self.clone()
	}
	fn shown_change(&self, change: &Change, _: &Follow, out: &mut Vec<Change>) {
		out.push(change.clone());
	}
}
