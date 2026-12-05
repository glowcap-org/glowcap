//! The one mapping from what the bot sends ([`Outgoing`]) to the session
//! command that does it. A send, a look, a keep, and a release of one line all
//! go through [`Command::of`], so the four can never name different commands.
use crate::bot::rooms::{Does, Outgoing};
use rooms_services::session::attached::Said;

/// The session command that edits a numbered line's text.
const EDIT_LINE: &str = "editLine";

pub(super) enum Command<'a> {
	/// `say`, with the links the line carries and where it belongs.
	Say { conversation: &'a str, said: Said<'a> },
	/// `editLine`, which a view sends as a command that returns data only.
	Rewrite([String; 3]),
}

impl<'a> Command<'a> {
	pub(super) fn of(line: &'a Outgoing<'a>) -> Self {
		let conversation = line.conversation.as_str();
		match line.does {
			Does::Say { links, place } => Self::Say {
				conversation,
				said: Said::linking(line.text, links).placed(place.0),
			},
			Does::Rewrite { line: number } => {
				Self::Rewrite([conversation.to_owned(), number.to_string(), line.text.to_owned()])
			}
		}
	}

	/// The name and arguments a view sends a rewrite by.
	pub(super) fn edit(arguments: &[String; 3]) -> (&'static str, &[String]) {
		(EDIT_LINE, arguments)
	}
}
