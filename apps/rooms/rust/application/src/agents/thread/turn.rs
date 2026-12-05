//! A thread's turn entry and the lines that placed it in the conversation.
use super::{FRAME_BYTES, Refusal};
use crate::{
	live::{Linked, plain::JSON_COST, transcript},
	room::{
		inbox::same_nick,
		line_ref::{self, LineRef},
		subject::{MAX_LINK, link_shaped},
	},
	word::MAX_WORD_BYTES,
};
use alloc::{string::String, vec::Vec};
use serde::{Deserialize, Serialize};

/// The most lines one line turn names as its askers.
pub const MAX_LINES: usize = 8;
pub(super) const MAX_JSON_BYTES: usize =
	JSON_COST * (MAX_WORD_BYTES + MAX_LINK) + (MAX_LINES + 1) * line_ref::MAX_JSON_BYTES + 4 * FRAME_BYTES;

/// Where the ask that began a turn came from.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Asked {
	/// Lines in the conversation, in the order they were said. A direct
	/// conversation's line is named by the number its author keeps it under,
	/// so a direct line from a peer that numbers none is left out.
	Lines { lines: Vec<LineRef> },
	/// A check-in the bot's schedule began.
	Schedule,
}

impl Asked {
	/// The members whose lines asked the turn, each once and in the order
	/// they first spoke.
	pub fn askers(&self) -> Vec<&str> {
		let Self::Lines { lines } = self else {
			return Vec::new();
		};
		let mut askers: Vec<&str> = Vec::new();
		for line in lines {
			if !askers.iter().any(|seen| same_nick(seen, line.from())) {
				askers.push(line.from());
			}
		}
		askers
	}
}

/// One turn a thread lists: the link to its transcript, where its ask came
/// from, and the line the agent posted to link the turn when it posted one.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Turn {
	pub transcript: Linked,
	pub asked: Asked,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub line: Option<LineRef>,
	/// The public share posted on that line, for acts after the line leaves history.
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub act_link: Option<String>,
}

impl Turn {
	pub(super) fn check(&self) -> Result<(), Refusal> {
		if self.transcript.kind.as_str() != transcript::KIND {
			return Err(Refusal::Turn);
		}
		if let Some(link) = &self.act_link
			&& (self.line.is_none() || !link_shaped(link))
		{
			return Err(Refusal::ActLink);
		}
		let Asked::Lines { lines } = &self.asked else {
			return Ok(());
		};
		if lines.len() > MAX_LINES {
			return Err(Refusal::Size);
		}
		for (at, line) in lines.iter().enumerate() {
			let said = |other: &LineRef| other.id() == line.id() && same_nick(other.from(), line.from());
			if lines[..at].iter().any(said) {
				return Err(Refusal::Turn);
			}
		}
		Ok(())
	}
}
