//! The lines the stand-in's conversations hold, as rows in `lines.jsonl`: one
//! per said line, numbered from 1 in the order they were said, with the text
//! it holds now and the links it carries. A rewrite changes the text of a row
//! and leaves its links, as a session's edit does.
use super::{
	super::{LineLinks, RoomsError, RoomsErrorKind, Spot},
	Files, append, rows, unreachable,
};
use serde::{Deserialize, Serialize};

const FILE: &str = "lines.jsonl";

/// One line a conversation holds.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Held {
	pub number: u64,
	pub conversation: String,
	pub text: String,
	#[serde(default, skip_serializing_if = "LineLinks::is_empty")]
	pub links: LineLinks,
	/// The thread the line opens or belongs to, none for the main stream.
	#[serde(default, skip_serializing_if = "Spot::is_main")]
	pub place: Spot,
}

/// The change one rewrite makes to a row, which later rows apply in order.
#[derive(Serialize, Deserialize)]
#[serde(untagged)]
enum Row {
	Said(Held),
	Rewrote { rewrote: u64, text: String },
}

impl Files {
	/// The lines the stand-in's conversations hold now.
	pub fn book(&self) -> Result<Vec<Held>, RoomsError> {
		let mut book: Vec<Held> = Vec::new();
		for row in rows::<Row>(&self.directory.join(FILE))? {
			match row {
				Row::Said(held) => book.push(held),
				Row::Rewrote { rewrote, text } => {
					if let Some(held) = book.iter_mut().find(|held| held.number == rewrote) {
						held.text = text;
					}
				}
			}
		}
		Ok(book)
	}

	/// Hold a new line and answer its number.
	pub(super) fn said(
		&self,
		conversation: &str,
		text: &str,
		(links, place): (&LineLinks, Spot),
	) -> Result<u64, RoomsError> {
		let number = u64::try_from(rows::<Row>(&self.directory.join(FILE))?.len())
			.map_err(unreachable)?
			.saturating_add(1);
		let held = Held {
			number,
			conversation: conversation.to_owned(),
			text: text.to_owned(),
			links: links.clone(),
			place,
		};
		append(&self.directory.join(FILE), &Row::Said(held))?;
		Ok(number)
	}

	/// Whether `conversation` holds line `number`, refused as the session
	/// refuses an edit of a line that is not there.
	pub(super) fn holds(&self, conversation: &str, number: u64) -> Result<(), RoomsError> {
		if self
			.book()?
			.iter()
			.any(|held| held.number == number && held.conversation == conversation)
		{
			return Ok(());
		}
		Err(RoomsError::new(
			RoomsErrorKind::Refused,
			format!("the stand-in holds no line {number} in {conversation}"),
		))
	}

	/// Change the text of line `number`, which must be held.
	pub(super) fn rewrote(&self, conversation: &str, number: u64, text: &str) -> Result<(), RoomsError> {
		self.holds(conversation, number)?;
		append(
			&self.directory.join(FILE),
			&Row::Rewrote {
				rewrote: number,
				text: text.to_owned(),
			},
		)
	}
}
