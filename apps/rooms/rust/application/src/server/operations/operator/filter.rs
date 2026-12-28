//! Narrowing a list by what its rows are. A search finds rows by their words,
//! and rows such as private rooms may have none to search for.
use super::{Category, REFERENCE_KINDS, rows::Row};
use alloc::vec::Vec;

/// The longest filter an ask may carry, which holds every term there is.
pub const MAX_FILTER: usize = 1024;

pub const VISIBILITIES: [&str; 2] = ["listed", "private"];
pub const ROOM_KINDS: [&str; 5] = ["local", "private", "peered", "pending-peered", "irc"];
pub const OCCUPANCY: [&str; 3] = [EMPTY, OCCUPIED, UNCOUNTED];
pub const EMPTY: &str = "empty";
const OCCUPIED: &str = "occupied";
/// Another directory runs the room, so who is in it is not known here.
const UNCOUNTED: &str = "uncounted";

/// What a tag answers. A row has one answer to each.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Question {
	Kind,
	Occupancy,
}

/// `category:tag` keeps only the rows so tagged, and `category:-tag` leaves
/// them out.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Term {
	category: Category,
	question: Question,
	tag: &'static str,
	out: bool,
}

/// The terms every list is narrowed by, as one text of them parted by spaces.
/// A term speaks for its own list alone.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Filter(Vec<Term>);

impl Filter {
	pub fn parse(text: &str) -> Option<Self> {
		if text.len() > MAX_FILTER {
			return None;
		}
		if text.is_empty() {
			return Some(Self::default());
		}
		text.split(' ').map(Term::parse).collect::<Option<_>>().map(Self)
	}

	pub fn shows(&self, category: Category, row: &Row) -> bool {
		let [kind, occupancy] = tags(row);
		self.admits(category, Question::Kind, kind) && self.admits(category, Question::Occupancy, occupancy)
	}

	/// Whether it narrows `category` at all.
	pub fn speaks_of(&self, category: Category) -> bool {
		self.0.iter().any(|term| term.category == category)
	}

	/// Whether every row it keeps of `category` is one nobody is in, so an act
	/// on those rows spares a room somebody joins first.
	pub fn only_empty(&self, category: Category) -> bool {
		!self.admits(category, Question::Occupancy, Some(OCCUPIED))
	}

	/// Each question narrows by itself, so a row passes all of them.
	fn admits(&self, category: Category, question: Question, tag: Option<&str>) -> bool {
		let mut terms = self
			.0
			.iter()
			.filter(|term| term.category == category && term.question == question);
		let named = |term: &Term| tag == Some(term.tag);
		let mut only = terms.clone().filter(|term| !term.out).peekable();
		(only.peek().is_none() || only.any(named)) && !terms.any(|term| term.out && named(term))
	}
}

impl core::fmt::Display for Filter {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		for (at, term) in self.0.iter().enumerate() {
			let gap = if at == 0 { "" } else { " " };
			let out = if term.out { "-" } else { "" };
			write!(f, "{gap}{}:{out}{}", term.category.name(), term.tag)?;
		}
		Ok(())
	}
}

impl Term {
	fn parse(text: &str) -> Option<Self> {
		let (category, tag) = text.split_once(':')?;
		let category = Category::parse(category)?;
		let (tag, out) = tag.strip_prefix('-').map_or((tag, false), |tag| (tag, true));
		let tag = match category {
			Category::Links => VISIBILITIES.into_iter().find(|known| *known == tag),
			Category::Stewardships => VISIBILITIES
				.into_iter()
				.chain([EMPTY, OCCUPIED])
				.find(|known| *known == tag),
			Category::Rooms => ROOM_KINDS.into_iter().chain(OCCUPANCY).find(|known| *known == tag),
			Category::References => REFERENCE_KINDS
				.into_iter()
				.map(super::ReferenceKind::name)
				.find(|known| *known == tag),
			Category::Registrations | Category::Sessions | Category::Trouble => None,
		}?;
		let question = if OCCUPANCY.contains(&tag) {
			Question::Occupancy
		} else {
			Question::Kind
		};
		Some(Self {
			category,
			question,
			tag,
			out,
		})
	}
}

/// What a filter can say of `row`: its kind, then who is in it.
fn tags(row: &Row) -> [Option<&'static str>; 2] {
	let occupancy = |empty: bool| if empty { EMPTY } else { OCCUPIED };
	match row {
		Row::Stewardship(row) => [Some(row.visibility.name()), Some(occupancy(row.members == 0))],
		Row::Link { visibility, .. } => [Some(visibility.name()), None],
		Row::Room { kind, members, .. } => [
			Some(kind.name()),
			Some(match kind {
				super::rows::RoomKind::Peered | super::rows::RoomKind::PendingPeered => UNCOUNTED,
				_ => occupancy(members.is_empty()),
			}),
		],
		Row::Reference { kind, .. } => [Some(kind.name()), None],
		Row::Registration { .. } | Row::Session { .. } | Row::Trouble { .. } => [None, None],
	}
}

#[cfg(test)]
mod tests {
	use super::{super::rows::RoomKind, *};
	use crate::server::operations::faces::Visibility;
	use alloc::{
		format,
		string::{String, ToString},
		vec,
	};

	fn room(kind: RoomKind, members: usize) -> Row {
		Row::Room {
			id: String::new(),
			kind,
			name: String::new(),
			origin: String::new(),
			proof: "local",
			retained: None,
			members: vec![Default::default(); members],
			members_more: false,
		}
	}

	#[test]
	fn a_term_narrows_only_its_own_list() {
		let filter = Filter::parse("references:membership rooms:-local rooms:-occupied").unwrap();
		let shows = |row: &Row| filter.shows(Category::Rooms, row);
		assert!(shows(&room(RoomKind::Private, 0)));
		assert!(!shows(&room(RoomKind::Private, 1)));
		assert!(!shows(&room(RoomKind::Local, 0)));
		assert!(shows(&room(RoomKind::Peered, 0)), "a room nobody counted is not empty");
		let link = Row::Link {
			name: String::new(),
			label: String::new(),
			visibility: Visibility::Private,
			version: String::new(),
		};
		assert!(filter.shows(Category::Links, &link));
		assert!(!Filter::parse("links:-private").unwrap().shows(Category::Links, &link));
	}

	#[test]
	fn a_row_answers_every_question_it_is_asked() {
		let filter = Filter::parse("rooms:private rooms:irc rooms:empty").unwrap();
		let shows = |kind, members| filter.shows(Category::Rooms, &room(kind, members));
		assert!(shows(RoomKind::Private, 0) && shows(RoomKind::Irc, 0));
		assert!(
			!shows(RoomKind::Private, 1),
			"a private room somebody is in is not empty"
		);
		assert!(!shows(RoomKind::Local, 0));
	}

	#[test]
	fn a_filter_says_when_it_keeps_only_empty_rooms() {
		for (text, only_empty) in [
			("rooms:-occupied", true),
			("rooms:empty", true),
			("rooms:irc rooms:empty", true),
			("rooms:empty rooms:occupied", false),
			("rooms:irc", false),
			("stewardships:-occupied", false),
			("", false),
		] {
			let filter = Filter::parse(text).unwrap();
			assert_eq!(filter.only_empty(Category::Rooms), only_empty, "{text}");
		}
	}

	#[test]
	fn leaving_out_every_answer_leaves_no_row() {
		let filter = Filter::parse("rooms:-empty rooms:-occupied rooms:-uncounted").unwrap();
		for row in [
			room(RoomKind::Local, 0),
			room(RoomKind::Irc, 2),
			room(RoomKind::Peered, 0),
		] {
			assert!(!filter.shows(Category::Rooms, &row));
		}
	}

	#[test]
	fn a_filter_is_written_as_it_is_read_and_refuses_any_other_word() {
		for text in ["", "references:membership", "stewardships:-private stewardships:-empty"] {
			assert_eq!(Filter::parse(text).unwrap().to_string(), text);
		}
		let long = format!("links:-private{}", " links:-private".repeat(MAX_FILTER));
		for text in [
			" ",
			"links",
			"links:",
			"links:empty",
			"rooms:listed",
			"sessions:you",
			"references:--membership",
			"other:membership",
			"links:-private ",
			&long,
		] {
			assert_eq!(Filter::parse(text), None, "{text}");
		}
	}
}
