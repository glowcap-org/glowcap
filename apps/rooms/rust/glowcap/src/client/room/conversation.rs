//! Conversation calls use membership authority. Returned line capabilities
//! have their own lifetime and can be delegated independently.
use super::*;
use crate::{Arguments, client::posted_line::PostedLine};
use rooms_application::room::{
	carries::{Carried, Carries},
	history::{self, History},
	place::{Place, ThreadWord},
	post::{self, Trailer, Verbs},
};

impl<D: Deadline + Tasks + Clone + 'static> Room<D> {
	pub async fn stage(
		&self,
		description: rooms_application::files::FileDescription,
	) -> Result<crate::client::files::Upload<D>, Error> {
		crate::client::files::Upload::stage(
			self.inner.client.clone(),
			&self.files()?,
			description,
			self.supports_retained(),
		)
		.await
	}
	pub fn file(
		&self,
		attachment: rooms_application::room::attachment::Attachment<Ref>,
	) -> crate::client::files::File<D> {
		crate::client::files::File::new(self.inner.client.clone(), attachment)
	}
	pub async fn say(&self, text: &str) -> Result<Option<PostedLine<D>>, Error> {
		self.say_carrying(text, &Carried::default()).await
	}
	/// Say a line with the previews its poster chose and the links it
	/// carries. A room that does not carry one of them gets the line
	/// without it, and `carries` says beforehand which it takes.
	pub async fn say_carrying(&self, text: &str, carried: &Carried) -> Result<Option<PostedLine<D>>, Error> {
		let unanswered = "the membership did not answer the line";
		self.post(&self.seat()?, &post::LINE, unanswered, text, carried).await
	}
	pub async fn post_files(&self, caption: &str) -> Result<Option<PostedLine<D>>, Error> {
		self.post_files_carrying(caption, &Carried::default()).await
	}
	/// Post the staged files under `caption`, with what `say_carrying` takes.
	pub async fn post_files_carrying(&self, caption: &str, carried: &Carried) -> Result<Option<PostedLine<D>>, Error> {
		let unanswered = "the room did not answer posting the files";
		self.post(&self.files()?, &post::FILES, unanswered, caption, carried)
			.await
	}
	async fn post(
		&self,
		target: &Ref,
		verbs: &Verbs,
		unanswered: &'static str,
		text: &str,
		carried: &Carried,
	) -> Result<Option<PostedLine<D>>, Error> {
		let request = self.next_request()?.consume(&self.inner.messages)?;
		// A room that said nothing gets the plain verb, which every room
		// answers.
		let carries = self.carries().unwrap_or(Carries::NOTHING);
		let previews = Some(&carried.previews).filter(|chosen| carries.previews && !chosen.is_empty());
		let threaded = carried.place != Place::Main || carried.act.is_some();
		if threaded && !carries.threads {
			return Err(glowcap::loam::refusal("this room does not carry threads").into());
		}
		let trailer = Trailer {
			links: Some(&carried.links).filter(|links| carries.links && !links.is_empty()),
			place: carried.place,
			act: carried.act.as_ref(),
		};
		if carries.retained {
			let (verb, args) = verbs.receipted(&mut Arguments, text, previews, &trailer, request);
			return self.retained_post(target, verb, &args, text, &trailer, request).await;
		}
		let (verb, args) = verbs.post(&mut Arguments, text, previews, &trailer, None);
		let reply = self.inner.client.call(target, verb, &args, unanswered).await?;
		PostedLine::from_room_reply(self.inner.client.clone(), reply)
	}
	/// The room's main stream, newest last.
	pub async fn history(&self) -> Result<Vec<history::Line>, Error> {
		self.history_rows(&[]).await
	}
	/// The lines of one open or retired thread, newest last.
	pub async fn thread_history(&self, word: ThreadWord) -> Result<Vec<history::Line>, Error> {
		self.history_rows(&[Argument::String(word.to_string())]).await
	}
	async fn history_rows(&self, args: &[Argument]) -> Result<Vec<history::Line>, Error> {
		let reply = self
			.inner
			.client
			.call(
				&self.seat()?,
				history::VERB,
				args,
				"the membership did not answer its history",
			)
			.await?;
		history_lines(&reply.0)
	}
}

/// Read the rows a seat answers `history` with, which a session's history
/// reader repeats unchanged.
pub(in crate::client) fn history_lines(reply: &Argument) -> Result<Vec<history::Line>, Error> {
	let rows = reply
		.as_list()
		.ok_or_else(|| glowcap::loam::refusal("invalid room history"))?;
	if rows.len() > history::MAX_LINES {
		return Err(history::Error::TooManyLines.into());
	}
	let mut history = History::default();
	for row in rows {
		let Some(fields) = row.as_list() else {
			continue;
		};
		history.push_row(
			fields.len(),
			|at| fields.get(at).and_then(Argument::as_str),
			|at| fields.get(at).and_then(number),
		)?;
	}
	Ok(history.into_lines())
}

// Numeric projection only: no timestamp policy or retained bignum copy. Rust's
// decimal-to-double conversion also handles integers outside i128, as JS does.
fn number(value: &Argument) -> Option<f64> {
	match value {
		Argument::Integer(value) => Some(*value as f64),
		Argument::Float(value) => Some(*value),
		Argument::BigInteger { negative, digits } => digits
			.parse::<f64>()
			.ok()
			.map(|value| if *negative { -value } else { value }),
		_ => None,
	}
}

#[cfg(test)]
mod tests {
	use super::{Argument, Error, history, history_lines};
	use crate::Arguments;
	use rooms_application::room::{
		links::{LineLink, LineLinks},
		message::LineId,
		place::Place,
	};

	/// A row as a seat writes it, with its time rewritten as `at`.
	fn row(at: Argument) -> Argument {
		let links = LineLinks::new([LineLink::new("terminal", "ocapn://a.example/s/b").unwrap()]).unwrap();
		let id = LineId::new(41).unwrap();
		let row = history::row::<Arguments>(
			id,
			"alice",
			"hello",
			0,
			&rooms_application::room::tail::Line {
				previews: &Default::default(),
				links: &links,
				place: Place::Main,
				act: None,
				author: None,
			},
		);
		let Argument::List(mut fields) = row else {
			panic!("a history row is a list");
		};
		fields[2] = at;
		Argument::List(fields)
	}

	#[test]
	fn a_history_row_reads_its_time_and_links_however_the_time_is_written() {
		let rows = Argument::List(vec![row(Argument::Integer(1_700)), row(Argument::Float(1_700.5))]);
		let lines = history_lines(&rows).unwrap();
		assert_eq!(lines.iter().map(|line| line.at).collect::<Vec<_>>(), [1_700.0, 1_700.5]);
		assert!(lines.iter().all(|line| line.links.bytes() > 0 && line.text == "hello"));
		assert!(lines.iter().all(|line| line.id.get() == 41));
	}

	#[test]
	fn history_never_demotes_stated_placement_to_main() {
		use rooms_application::room::place::ThreadWord;
		let word = ThreadWord::from_bits(1);
		for place in [Place::Main, Place::Opens(word), Place::In(word)] {
			let Argument::List(mut fields) = row(Argument::Integer(1)) else {
				unreachable!()
			};
			fields[6] = place.encode().unwrap_or_default().into();
			let lines = history_lines(&Argument::List(vec![Argument::List(fields)])).unwrap();
			assert_eq!(lines.len(), 1);
			assert_eq!(lines[0].place, place);
		}
		for value in [
			Argument::String("in:short".into()),
			"future:place".into(),
			Argument::Boolean(false),
		] {
			let Argument::List(mut fields) = row(Argument::Integer(1)) else {
				unreachable!()
			};
			fields[6] = value;
			assert!(
				history_lines(&Argument::List(vec![Argument::List(fields)]))
					.unwrap()
					.is_empty()
			);
		}
		// An older row with an id and no placement column is still main.
		let Argument::List(mut fields) = row(Argument::Integer(1)) else {
			unreachable!()
		};
		fields.truncate(6);
		let lines = history_lines(&Argument::List(vec![Argument::List(fields)])).unwrap();
		assert_eq!(lines.len(), 1);
		assert_eq!(lines[0].place, Place::Main);
	}

	#[test]
	fn a_reply_that_is_not_bounded_rows_is_refused() {
		assert!(history_lines(&"rows".into()).is_err());
		let many = Argument::List(vec![Argument::Void; history::MAX_LINES + 1]);
		assert!(matches!(
			history_lines(&many),
			Err(Error::History(history::Error::TooManyLines))
		));
	}
}
