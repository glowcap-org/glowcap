//! What a `say` says, and the one command that says it.
use super::{Command, Deadline, Error, Tasks, View};
use rooms_application::room::{links::LineLinks, place::Place};

/// What a `say` says: the text of its line, the links the line carries, and
/// where it belongs. Text alone converts, so a line without links is said in
/// the main stream as its text.
#[derive(Clone, Copy)]
pub struct Said<'a> {
	text: &'a str,
	links: Option<&'a LineLinks>,
	place: Place,
}
impl<'a> Said<'a> {
	/// `text` in a line that carries `links`.
	pub fn linking(text: &'a str, links: &'a LineLinks) -> Self {
		Self {
			text,
			links: Some(links),
			place: Place::Main,
		}
	}
	/// This line, belonging at `place`.
	#[must_use]
	pub fn placed(self, place: Place) -> Self {
		Self { place, ..self }
	}
}
impl<'a> From<&'a str> for Said<'a> {
	fn from(text: &'a str) -> Self {
		Self {
			text,
			links: None,
			place: Place::Main,
		}
	}
}
impl<'a> From<&'a String> for Said<'a> {
	fn from(text: &'a String) -> Self {
		text.as_str().into()
	}
}

impl<D: Deadline + Tasks + Clone + 'static> View<D> {
	/// The one command a `say` prepares, so a send, its keep, and its release
	/// name the same intent. Links and the place follow a selection, so a line
	/// that has either says the empty selection first, empty text for the part
	/// it lacks, and an act slot of empty text before the place. A line with
	/// neither sends none of them.
	pub(super) async fn say_command(
		&self,
		operation: &str,
		base: u64,
		conversation: &str,
		said: Said<'_>,
	) -> Result<Command<D>, Error> {
		let mut arguments = vec![conversation.into(), said.text.into()];
		let links = said.links.filter(|links| !links.is_empty());
		let place = said.place.encode();
		if links.is_some() || place.is_some() {
			arguments.extend(["[]".into(), links.map_or_else(String::new, LineLinks::encode)]);
		}
		if let Some(place) = place {
			arguments.extend([String::new(), place]);
		}
		self.prepared(operation, base, "say", &arguments).await
	}
}
