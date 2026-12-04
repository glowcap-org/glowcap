//! Admission of a room's optional retained conversation. Wire decoding stays
//! in the binding. Malformed display rows are ignored without retaining caps.
use alloc::{string::String, vec::Vec};

/// The membership history verb returns at most this many of the server's last lines.
pub const MAX_LINES: usize = 100;
pub const MAX_BYTES: usize = 2 * 1024 * 1024;
pub use crate::protocol_data::HISTORY as VERB;

#[derive(Debug, PartialEq)]
pub struct Line {
	/// The id the room gave the line when it was said, the one its live
	/// notices carry. It names the line for display and provenance only.
	pub id: super::message::LineId,
	pub from: String,
	pub text: String,
	pub at: f64,
	pub previews: crate::open_graph::Selection,
	pub links: super::links::LineLinks,
	/// Where the line belongs: the main stream, or a thread.
	pub place: super::place::Place,
	/// What the line does to a live object, in a thread.
	pub act: Option<super::act::Act>,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
	TooManyLines,
	TooManyBytes,
}
impl core::fmt::Display for Error {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		f.write_str(match self {
			Self::TooManyLines => "the room's history exceeds its line limit",
			Self::TooManyBytes => "the room's history exceeds its byte limit",
		})
	}
}
impl core::error::Error for Error {}

#[derive(Default)]
pub struct History {
	lines: Vec<Line>,
	bytes: usize,
}
/// One row of a seat's answer: who said the line, its text, when, its
/// previews, its links, its id, then its place and its act, each empty when
/// the line has none. `History::push_row` takes them in this order.
pub fn row<B: super::BuildArguments>(
	id: super::message::LineId,
	from: &str,
	text: &str,
	at: u64,
	parts: &super::tail::Line<'_>,
) -> B::Value {
	B::list(alloc::vec![
		B::text(from),
		B::text(text),
		B::integer(at),
		B::text(&parts.previews.encode()),
		B::text(&parts.links.encode()),
		B::integer(id.get()),
		B::text(&parts.place.encode().unwrap_or_default()),
		B::text(&parts.act.map(super::act::Act::encode).unwrap_or_default()),
	])
}

impl History {
	/// Take one row as `row` wrote it. `text` reads the part at a position
	/// as text and `number` reads one as a number, each from the reader's own
	/// values. A part that does not read is left out, and a row without a
	/// speaker or a valid id is no line, so it is skipped.
	pub fn push_row<'a>(
		&mut self,
		fields: usize,
		text: impl Fn(usize) -> Option<&'a str>,
		number: impl Fn(usize) -> Option<f64>,
	) -> Result<(), Error> {
		let Some(id) = number(5).and_then(super::message::LineId::from_number) else {
			return Ok(());
		};
		let from = text(0).unwrap_or("");
		if from.is_empty() {
			return Ok(());
		}
		let said = text(1).unwrap_or("");
		// A missing or empty column is legacy main-stream placement. A
		// present non-text or malformed place must not move a thread to main.
		if fields > 6 && text(6).is_none() {
			return Ok(());
		}
		let part = |at| text(at).filter(|part| !part.is_empty());
		let Ok(carried) = super::carries::Carried::heard(said, text(3), text(4), part(6), part(7)) else {
			return Ok(());
		};
		self.push(id, from, said, number(2), carried)
	}
	fn push(
		&mut self,
		id: super::message::LineId,
		from: &str,
		text: &str,
		at: Option<f64>,
		carried: super::carries::Carried,
	) -> Result<(), Error> {
		if self.lines.len() == MAX_LINES {
			return Err(Error::TooManyLines);
		}
		let bytes = core::mem::size_of::<Line>()
			.saturating_add(from.len())
			.saturating_add(text.len())
			.saturating_add(carried.retained_bytes());
		if bytes > MAX_BYTES.saturating_sub(self.bytes) {
			return Err(Error::TooManyBytes);
		}
		let super::carries::Carried {
			previews,
			links,
			place,
			act,
			..
		} = carried;
		self.lines.push(Line {
			id,
			from: from.into(),
			text: text.into(),
			at: at.unwrap_or(0.0),
			previews,
			links,
			place,
			act,
		});
		self.bytes += bytes;
		Ok(())
	}
	pub fn into_lines(self) -> Vec<Line> {
		self.lines
	}
}
