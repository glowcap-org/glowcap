//! What a line carries after its files. A room's notice and a direct line
//! write it the same way, so both read it here.
use super::{
	ArgumentView, TextEncoder,
	act::{self, Act},
	author::{self, Author},
	carries::Carried,
	correlation,
	links::LineLinks,
	message::LineId,
	number,
	place::{self, Place},
};
use crate::open_graph::{self, Selection};
use alloc::{string::ToString, vec::Vec};

/// Write the tail of a room's notice: the previews, which a room states even
/// when its line has none, the links when the line has any, the operation it
/// answers, and where the line belongs and what it does when it says so.
pub fn notice<E: TextEncoder>(e: &mut E, line: Line<'_>, operation: Option<&str>, out: &mut Vec<E::Value>) {
	write(
		e,
		&Parts {
			previews: Some(line.previews),
			links: line.links,
			operation,
			place: line.place,
			act: line.act,
			number: None,
			author: line.author,
		},
		out,
	);
}

/// What a kept line carries after its text, borrowed for its notice.
#[derive(Clone, Copy)]
pub struct Line<'a> {
	pub previews: &'a Selection,
	pub links: &'a LineLinks,
	pub place: Place,
	pub act: Option<&'a Act>,
	pub author: Option<Author>,
}

/// Write the tail of a direct line: each part its poster gave, and nothing
/// for a line that carries nothing. The direct session marker tells where
/// the message was sent from. A direct peer may be one that takes a text and a
/// reply capability and knows no tail, so a plain line must reach it as
/// exactly that.
///
/// A line that has a tail, which every numbered line does, writes the slot
/// after its text first: `reply_slot` gives the reply capability, or `false`
/// when the route has none. A peer that knows no tail reads that slot as its
/// reply and ignores the rest.
pub fn direct<E: TextEncoder>(e: &mut E, carried: &Carried, out: &mut Vec<E::Value>) {
	let previews = Some(&carried.previews).filter(|previews| !previews.is_empty());
	write(
		e,
		&Parts {
			previews,
			links: &carried.links,
			operation: None,
			place: direct_place(carried.place),
			act: carried.act.as_ref(),
			number: carried.number,
			author: None,
		},
		out,
	);
}

/// A direct conversation has no room-thread places.
pub(crate) const fn direct_place(place: Place) -> Place {
	if place.in_direct() { place } else { Place::Main }
}

/// The slot that follows a direct line's text: the route's reply capability,
/// or `unset` (the `false` of the wire) when the line has a tail and the route
/// has no reply. A line with neither has no slot.
pub fn reply_slot<V>(reply: Option<V>, tail: &[V], unset: V) -> Option<V> {
	reply.or_else(|| (!tail.is_empty()).then_some(unset))
}

/// The parts a tail may write, each written only when present.
#[derive(Clone, Copy)]
struct Parts<'a> {
	previews: Option<&'a Selection>,
	links: &'a LineLinks,
	operation: Option<&'a str>,
	place: Place,
	act: Option<&'a Act>,
	number: Option<LineId>,
	author: Option<Author>,
}

/// Write each part that is present, in the order `Tail::read` takes them.
fn write<E: TextEncoder>(e: &mut E, parts: &Parts<'_>, out: &mut Vec<E::Value>) {
	let Parts {
		previews,
		links,
		operation,
		place,
		act,
		number,
		author,
	} = *parts;
	let mut part = |tag: &str, value| out.extend([e.text(tag.into()), e.text(value)]);
	if let Some(previews) = previews {
		part(open_graph::WIRE_TAG, previews.encode());
	}
	if !links.is_empty() {
		part(super::links::WIRE_TAG, links.encode());
	}
	if let Some(operation) = operation {
		part(correlation::TAG, operation.into());
	}
	if let Some(place) = place.encode() {
		part(place::WIRE_TAG, place);
	}
	if let Some(act) = act {
		part(act::WIRE_TAG, act.encode());
	}
	if let Some(number) = number {
		part(number::WIRE_TAG, number::encode(number));
	}
	if let Some(author) = author {
		part(super::author::LINE_TAG, author.to_string());
	}
}

/// The previews a line's poster chose, its links, the operation it answers,
/// where it belongs, what it does, and the number its author keeps it under.
/// Each is a tag and a value, in this order, and each is display or
/// bookkeeping, so none of them can cost the line its text. A direct line
/// answers no operation and carries no room-thread place, and a room numbers its own
/// lines, so each reader takes the parts its line can carry.
#[derive(Default)]
pub(crate) struct Tail<'a> {
	pub previews: Selection,
	pub links: LineLinks,
	pub operation: Option<&'a str>,
	pub place: Place,
	pub act: Option<Act>,
	pub number: Option<LineId>,
	pub author: Option<Author>,
}
impl<'a> Tail<'a> {
	/// Unreadable display values are absent, while a stated place must read.
	/// What follows the recognized parts and is not understood is absent
	/// too. A known tag left there was repeated, out of order, or cut off
	/// from its value, so the tail is ambiguous and is refused.
	pub fn read<A: ArgumentView>(text: &str, mut rest: &'a [A]) -> Result<Self, place::Invalid> {
		let mut part = |tag: &str| match rest {
			[first, value, after @ ..] if first.text() == Some(tag) => {
				rest = after;
				Some(value)
			}
			_ => None,
		};
		let previews = part(open_graph::WIRE_TAG).and_then(ArgumentView::text);
		let has_preview_envelope = previews.is_some();
		let links = part(super::links::WIRE_TAG).and_then(ArgumentView::text);
		let operation = part(correlation::TAG).and_then(ArgumentView::text);
		let place = part(place::WIRE_TAG)
			.map(|value| value.text().ok_or(place::Invalid::Shape))
			.transpose()?;
		let act = part(act::WIRE_TAG).and_then(ArgumentView::text);
		let number = part(number::WIRE_TAG).and_then(ArgumentView::text);
		let author = part(author::LINE_TAG).and_then(ArgumentView::text);
		let known = [
			open_graph::WIRE_TAG,
			super::links::WIRE_TAG,
			correlation::TAG,
			place::WIRE_TAG,
			act::WIRE_TAG,
			number::WIRE_TAG,
			author::LINE_TAG,
		];
		if rest
			.iter()
			.filter_map(ArgumentView::text)
			.any(|word| known.contains(&word))
		{
			return Err(place::Invalid::Shape);
		}
		let Carried {
			previews,
			links,
			place,
			act,
			..
		} = Carried::heard(text, previews, links, place, act)?;
		Ok(Self {
			previews,
			links,
			operation: operation.filter(|value| has_preview_envelope && correlation::valid(value)),
			place,
			act,
			number: number.and_then(number::decode),
			author: author.and_then(Author::parse),
		})
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::room::test_value::{Value, ValueEncoder};
	use alloc::vec;

	fn texts(values: &[Value]) -> Vec<&str> {
		values.iter().filter_map(ArgumentView::text).collect()
	}

	/// A plain direct line must reach a peer that knows no tail as its text
	/// and nothing else. A line with links sends them and no empty previews.
	#[test]
	fn a_direct_line_sends_only_the_parts_its_poster_gave() {
		let mut out = Vec::new();
		direct(&mut ValueEncoder, &Carried::default(), &mut out);
		assert!(out.is_empty());
		let links = LineLinks::fixture();
		let carried = Carried {
			links: links.clone(),
			..Carried::default()
		};
		direct(&mut ValueEncoder, &carried, &mut out);
		assert_eq!(texts(&out), [crate::room::links::WIRE_TAG, &links.encode()]);
	}

	/// A room states its previews on every line, so a reader finds the
	/// operation a line answers in one place.
	#[test]
	fn a_room_notice_states_its_previews_when_the_line_has_none() {
		let mut out = Vec::new();
		let operation = "0123456789abcdef0123456789abcdef";
		notice(
			&mut ValueEncoder,
			Line {
				previews: &Selection::default(),
				links: &LineLinks::default(),
				place: Place::Main,
				act: None,
				author: None,
			},
			Some(operation),
			&mut out,
		);
		assert_eq!(texts(&out), [open_graph::WIRE_TAG, "[]", correlation::TAG, operation]);
	}

	fn thread() -> (Place, Act) {
		let word = crate::room::place::ThreadWord::from_bits(0xfeed);
		let act = Act::new("ocapn://abc.tcp-testing-only/s/one", "answer", b"3:b").unwrap();
		(Place::In(word), act)
	}

	/// The place and the act follow the operation, in that order, and a
	/// reader that knows them takes both back.
	#[test]
	fn a_room_notice_carries_its_place_and_act_after_the_operation() {
		let (place, act) = thread();
		let mut out = Vec::new();
		let operation = "0123456789abcdef0123456789abcdef";
		let line = Line {
			author: None,
			previews: &Selection::default(),
			links: &LineLinks::default(),
			place,
			act: Some(&act),
		};
		notice(&mut ValueEncoder, line, Some(operation), &mut out);
		assert_eq!(
			texts(&out),
			[
				open_graph::WIRE_TAG,
				"[]",
				correlation::TAG,
				operation,
				place::WIRE_TAG,
				&place.encode().unwrap(),
				act::WIRE_TAG,
				&act.encode()
			]
		);
		let read = Tail::read("", &out).unwrap();
		assert_eq!(
			(read.operation, read.place, read.act.as_ref()),
			(Some(operation), place, Some(&act))
		);
		// A line in the main stream says no place and no act.
		let mut main = Vec::new();
		let line = Line {
			place: Place::Main,
			act: None,
			..line
		};
		notice(&mut ValueEncoder, line, None, &mut main);
		assert_eq!(texts(&main), [open_graph::WIRE_TAG, "[]"]);
		let read = Tail::read("", &main).unwrap();
		assert_eq!((read.place, read.act), (Place::Main, None));
	}

	/// A direct line sends the parts its poster gave, act and number among
	/// them, and no place, because the conversation is its own thread. A
	/// reader that knows them takes both back.
	#[test]
	fn a_direct_line_sends_its_act_and_number_without_a_place() {
		let (place, act) = thread();
		let number = LineId::new(12).unwrap();
		let carried = Carried {
			place,
			act: Some(act.clone()),
			number: Some(number),
			..Carried::default()
		};
		let mut out = Vec::new();
		direct(&mut ValueEncoder, &carried, &mut out);
		assert_eq!(texts(&out), [act::WIRE_TAG, &act.encode(), number::WIRE_TAG, "12"]);
		let read = Tail::read("", &out).unwrap();
		assert_eq!(
			(read.place, read.act.as_ref(), read.number),
			(Place::Main, Some(&act), Some(number))
		);
		// A number alone is a tail.
		let numbered = Carried {
			number: Some(number),
			..Carried::default()
		};
		let mut out = Vec::new();
		direct(&mut ValueEncoder, &numbered, &mut out);
		assert_eq!(texts(&out), [number::WIRE_TAG, "12"]);
		assert_eq!(Tail::read("", &out).unwrap().number, Some(number));
	}

	/// A room notice states no number, and a number that does not read is
	/// absent while the part after it stands.
	#[test]
	fn a_number_that_does_not_read_is_absent() {
		let (_, act) = thread();
		let args = |parts: &[&str]| parts.iter().map(|part| Value::Text((*part).into())).collect::<Vec<_>>();
		let read = |parts: &[&str]| {
			let args = args(parts);
			let tail = Tail::read("", &args).unwrap();
			(tail.number, tail.act.is_some())
		};
		assert_eq!(
			read(&[act::WIRE_TAG, &act.encode(), number::WIRE_TAG, "012"]),
			(None, true)
		);
		assert_eq!(read(&[number::WIRE_TAG, "0"]), (None, false));
		assert_eq!(read(&[number::WIRE_TAG, "7"]), (LineId::new(7), false));
		// A known part out of order is ambiguous, rather than a new extension.
		assert!(Tail::read("", &args(&[number::WIRE_TAG, "7", act::WIRE_TAG, &act.encode()])).is_err());
		let mut notice = Vec::new();
		let line = Line {
			author: None,
			previews: &Selection::default(),
			links: &LineLinks::default(),
			place: Place::Main,
			act: None,
		};
		super::notice(&mut ValueEncoder, line, None, &mut notice);
		assert_eq!(Tail::read("", &notice).unwrap().number, None);
	}

	#[test]
	fn unknown_extensions_preserve_placement_and_ambiguous_placement_is_refused() {
		let (place, act) = thread();
		let encoded = place.encode().unwrap();
		let args = |parts: &[&str]| parts.iter().map(|part| Value::Text((*part).into())).collect::<Vec<_>>();
		let extended = args(&[place::WIRE_TAG, &encoded, act::WIRE_TAG, &act.encode(), "later-v1", "x"]);
		let tail = Tail::read("", &extended).unwrap();
		assert_eq!((tail.place, tail.act), (place, Some(act.clone())));
		let acting = act.encode();
		for parts in [
			vec![place::WIRE_TAG, "in:short"],
			vec![place::WIRE_TAG, "future:place"],
			vec![place::WIRE_TAG, &encoded, place::WIRE_TAG, &encoded],
			vec![act::WIRE_TAG, &acting, place::WIRE_TAG, &encoded],
			vec![place::WIRE_TAG],
			vec![place::WIRE_TAG, &encoded, "later-v1", "x", place::WIRE_TAG],
			vec!["later-v1", place::WIRE_TAG, &encoded],
		] {
			assert!(Tail::read("", &args(&parts)).is_err());
		}
		// A reader keeps a line whose later arguments it does not understand.
		let unread = args(&[place::WIRE_TAG, &encoded, "later-v1"]);
		assert_eq!(Tail::read("", &unread).unwrap().place, place);
		let cut_short = args(&["later-v1", "x", "later-v2"]);
		assert_eq!(Tail::read("", &cut_short).unwrap().place, Place::Main);
		assert!(Tail::read("", &[Value::Text(place::WIRE_TAG.into()), Value::Boolean(false)]).is_err());
	}
}
