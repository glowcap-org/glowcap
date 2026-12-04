//! The verbs a member posts with and what each takes after its text. A
//! room's seat and its files facet have the same four, so a server reads
//! them and a client picks among them through one table.
use super::{
	ArgumentView, DataEncoder, TextEncoder,
	act::{self, Act},
	carries::Carried,
	correlation,
	links::{self, LineLinks},
	place::{self, Place},
	receipt,
};
use crate::{
	open_graph::{self, Selection},
	protocol_data,
};
use alloc::{string::String, vec, vec::Vec};

/// How a post verb lays out what follows its text. Every shape but the plain
/// one also takes the line's links, place, and act after its own arguments,
/// each as a tag and a value, in that order, and each only when the line has
/// it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Shape {
	/// The text alone.
	Plain,
	/// A preview selection.
	Selected,
	/// A preview selection, or `false` for none, then the request its
	/// receipt names.
	Receipted,
	/// A preview selection, then the operation the line answers.
	Correlated,
}

impl Shape {
	/// How many arguments of its own the shape takes after the text.
	const fn own(self) -> usize {
		match self {
			Self::Plain => 0,
			Self::Selected => 1,
			Self::Receipted | Self::Correlated => 2,
		}
	}
	/// Whether a post of this shape names a request or an operation, which
	/// is the second argument of its own.
	const fn names(self) -> bool {
		self.own() == 2
	}
	/// The request or the operation among a post's arguments, the last of
	/// its own. Its reader says whether it is one, so a post is answered
	/// about its request even when the rest of it does not read.
	pub fn named<A>(self, args: &[A]) -> Option<&A> {
		args.get(self.own()).filter(|_| self.names())
	}
}

/// The verbs of one kind of post, by shape.
#[derive(Clone, Copy, Debug)]
pub struct Verbs {
	pub plain: &'static str,
	pub selected: &'static str,
	pub receipted: &'static str,
	pub correlated: &'static str,
}

/// A line said to a seat.
pub const LINE: Verbs = Verbs {
	plain: protocol_data::POST,
	selected: open_graph::ROOM_POST_VERB,
	receipted: receipt::POST,
	correlated: correlation::POST,
};
/// The staged files published through a files facet.
pub const FILES: Verbs = Verbs {
	plain: protocol_data::POST_FILES,
	selected: open_graph::ROOM_POST_FILES_VERB,
	receipted: receipt::POST_FILES,
	correlated: correlation::POST_FILES,
};

/// What a post carries after its verb's own arguments.
#[derive(Clone, Copy, Debug, Default)]
pub struct Trailer<'a> {
	pub links: Option<&'a LineLinks>,
	pub place: Place,
	pub act: Option<&'a Act>,
}
impl<'a> Trailer<'a> {
	/// The parts `carried` holds, each sent only when it says something.
	pub fn of(carried: &'a Carried) -> Self {
		Self {
			links: Some(&carried.links).filter(|links| !links.is_empty()),
			place: carried.place,
			act: carried.act.as_ref(),
		}
	}
	fn is_empty(&self) -> bool {
		self.links.is_none() && self.place == Place::Main && self.act.is_none()
	}
	/// Write each part that is present, in the order `read` takes them.
	fn write<E: TextEncoder>(&self, encoder: &mut E, args: &mut Vec<E::Value>) {
		if let Some(links) = self.links {
			args.extend([encoder.text(links::WIRE_TAG.into()), encoder.text(links.encode())]);
		}
		if let Some(place) = self.place.encode() {
			args.extend([encoder.text(place::WIRE_TAG.into()), encoder.text(place)]);
		}
		if let Some(act) = self.act {
			args.extend([encoder.text(act::WIRE_TAG.into()), encoder.text(act.encode())]);
		}
	}
}

impl Verbs {
	/// The shape `verb` takes, or none when it is not one of these.
	pub fn shape(&self, verb: &str) -> Option<Shape> {
		[
			(self.plain, Shape::Plain),
			(self.selected, Shape::Selected),
			(self.receipted, Shape::Receipted),
			(self.correlated, Shape::Correlated),
		]
		.into_iter()
		.find_map(|(known, shape)| (known == verb).then_some(shape))
	}

	/// The verb and the arguments that say `text` with `previews` and the
	/// `trailer`, in the order `read` takes them. A line that names the
	/// `operation` it answers is correlated. The trailer follows a selection,
	/// so a line that has one takes a verb with a selection even when nothing
	/// is selected.
	pub fn post<E: TextEncoder>(
		&self,
		encoder: &mut E,
		text: &str,
		previews: Option<&Selection>,
		trailer: &Trailer<'_>,
		operation: Option<&str>,
	) -> (&'static str, Vec<E::Value>) {
		let mut args = vec![encoder.text(text.into())];
		let verb = if operation.is_none() && previews.is_none() && trailer.is_empty() {
			self.plain
		} else {
			args.push(encoder.text(previews.map_or_else(|| Selection::default().encode(), Selection::encode)));
			match operation {
				Some(operation) => {
					args.push(encoder.text(operation.into()));
					self.correlated
				}
				None => self.selected,
			}
		};
		trailer.write(encoder, &mut args);
		(verb, args)
	}

	/// The verb and the arguments of a line whose receipt answers `request`.
	/// It says `false` where nothing is selected, and is otherwise as `post`
	/// writes it.
	pub fn receipted<E: DataEncoder>(
		&self,
		encoder: &mut E,
		text: &str,
		previews: Option<&Selection>,
		trailer: &Trailer<'_>,
		request: u64,
	) -> (&'static str, Vec<E::Value>) {
		let selected = match previews {
			Some(chosen) => encoder.text(chosen.encode()),
			None => encoder.boolean(false),
		};
		let mut args = vec![encoder.text(text.into()), selected, encoder.integer(request)];
		trailer.write(encoder, &mut args);
		(self.receipted, args)
	}
}

/// Whether `verb` posts a line or files, in any shape.
pub fn posts(verb: &str) -> bool {
	LINE.shape(verb).or_else(|| FILES.shape(verb)).is_some()
}

/// Why a post's arguments are not a line.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Invalid {
	/// The arguments are not the ones the verb takes.
	Fields,
	Previews(open_graph::SelectionError),
	Links(links::Invalid),
	Place(place::Invalid),
	Act(act::Invalid),
}
impl core::fmt::Display for Invalid {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		match self {
			Self::Fields => f.write_str("post needs text and the selected delivery fields"),
			Self::Previews(error) => error.fmt(f),
			Self::Links(error) => error.fmt(f),
			Self::Place(error) => error.fmt(f),
			Self::Act(error) => error.fmt(f),
		}
	}
}
impl core::error::Error for Invalid {}
impl From<Invalid> for String {
	fn from(error: Invalid) -> Self {
		alloc::format!("{error}")
	}
}

/// The most arguments a post's trailer holds: a tag and a value for each of
/// the links, the place, and the act.
const MAX_TRAILER: usize = 6;

/// Read what a posted line carries from the arguments after its text. Every
/// verb that takes a selection takes the line's links, place, and act after
/// its own arguments, and each part is taken exactly or the post is refused.
pub fn read<A: ArgumentView>(
	shape: Shape,
	text: &str,
	mut rest: impl ExactSizeIterator<Item = A>,
) -> Result<Carried, Invalid> {
	let own = shape.own();
	let trailer = rest.len().checked_sub(own).ok_or(Invalid::Fields)?;
	if trailer > MAX_TRAILER || trailer % 2 != 0 || (trailer != 0 && shape == Shape::Plain) {
		return Err(Invalid::Fields);
	}
	let Some(selection) = rest.next() else {
		return Ok(Default::default());
	};
	let previews = if shape == Shape::Receipted && selection.boolean() == Some(false) {
		Default::default()
	} else {
		let encoded = selection.text().ok_or(open_graph::SelectionError::Shape);
		encoded
			.and_then(|encoded| Selection::decode(text, encoded))
			.map_err(Invalid::Previews)?
	};
	if shape.names() {
		// The request or the operation, which `Shape::named` hands its reader.
		rest.next();
	}
	let trailer: Vec<A> = rest.collect();
	let mut after = &trailer[..];
	let mut part = |tag: &str| match after {
		[first, value, rest @ ..] if first.text() == Some(tag) => {
			after = rest;
			Some(value)
		}
		_ => None,
	};
	let links = match part(links::WIRE_TAG) {
		Some(value) => {
			LineLinks::decode(value.text().ok_or(Invalid::Links(links::Invalid::Shape))?).map_err(Invalid::Links)?
		}
		None => LineLinks::default(),
	};
	let place = match part(place::WIRE_TAG) {
		Some(value) => {
			Place::decode(value.text().ok_or(Invalid::Place(place::Invalid::Shape))?).map_err(Invalid::Place)?
		}
		None => Place::Main,
	};
	let act = match part(act::WIRE_TAG) {
		Some(value) => Some(Act::decode(value.text().ok_or(Invalid::Act(act::Invalid::Shape))?).map_err(Invalid::Act)?),
		None => None,
	};
	// A pair the verb does not take, or one out of order, is no line.
	if !after.is_empty() {
		return Err(Invalid::Fields);
	}
	Ok(Carried {
		previews,
		links,
		place,
		act,
		number: None,
	})
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::room::{
		place::ThreadWord,
		test_value::{Value, ValueEncoder},
	};

	const WORD: ThreadWord = ThreadWord::from_bits(0xabc);

	fn thread_act() -> Act {
		Act::new("ocapn://abc.tcp-testing-only/s/one", "stop", b"").unwrap()
	}

	#[test]
	fn each_post_verb_has_one_shape_in_its_own_table() {
		for verbs in [LINE, FILES] {
			assert_eq!(verbs.shape(verbs.plain), Some(Shape::Plain));
			assert_eq!(verbs.shape(verbs.selected), Some(Shape::Selected));
			assert_eq!(verbs.shape(verbs.receipted), Some(Shape::Receipted));
			assert_eq!(verbs.shape(verbs.correlated), Some(Shape::Correlated));
			assert!(
				[verbs.plain, verbs.selected, verbs.receipted, verbs.correlated]
					.into_iter()
					.all(posts)
			);
		}
		assert_eq!(LINE.shape(FILES.plain), None);
		assert_eq!(FILES.shape(LINE.receipted), None);
		assert_eq!(LINE.shape("typing"), None);
		assert!(!posts("typing"));
	}

	#[test]
	fn a_post_reads_back_as_what_its_poster_wrote() {
		let said = "see https://example.com/";
		let chosen = Selection::decode(said, r#"["https://example.com/"]"#).unwrap();
		let linked = LineLinks::fixture();
		let acting = thread_act();
		for previews in [None, Some(&chosen)] {
			for links in [None, Some(&linked)] {
				for (place, act) in [
					(Place::Main, None),
					(Place::Opens(WORD), None),
					(Place::In(WORD), Some(&acting)),
				] {
					let trailer = Trailer { links, place, act };
					let plain = previews.is_none() && trailer.is_empty();
					let posted = [None, Some("op-1")].map(|operation| {
						let expected = match operation {
							Some(_) => Shape::Correlated,
							None if plain => Shape::Plain,
							None => Shape::Selected,
						};
						let post = LINE.post(&mut ValueEncoder, said, previews, &trailer, operation);
						(post, expected, operation.map(|operation| Value::Text(operation.into())))
					});
					let receipted = (
						LINE.receipted(&mut ValueEncoder, said, previews, &trailer, 7),
						Shape::Receipted,
						Some(Value::Integer(7)),
					);
					for ((verb, args), expected, named) in posted.into_iter().chain([receipted]) {
						let shape = LINE.shape(verb).unwrap();
						assert_eq!(shape, expected);
						assert_eq!(shape.named(&args), named.as_ref());
						let carried = Carried {
							previews: previews.cloned().unwrap_or_default(),
							links: links.cloned().unwrap_or_default(),
							place,
							act: act.cloned(),
							number: None,
						};
						assert_eq!(read(shape, said, args[1..].iter()), Ok(carried), "{verb}");
					}
				}
			}
		}
	}

	#[test]
	fn a_post_carries_exactly_what_its_verb_takes() {
		let text = |text: &str| Value::Text(text.into());
		let said = "see https://example.com/";
		let chosen = text(r#"["https://example.com/"]"#);
		let links = [text(links::WIRE_TAG), text(&LineLinks::fixture().encode())];
		let read = |shape, rest: &[&Value]| read(shape, said, rest.iter().copied());
		let previews = |carried: Carried| (carried.previews.urls().len(), carried.links);
		let place = text(&Place::In(WORD).encode().unwrap());
		let act = text(&thread_act().encode());
		let place_tag = text(place::WIRE_TAG);
		let act_tag = text(act::WIRE_TAG);
		let third = Value::Integer(7);
		// Each verb with its own arguments, then with the links after them.
		assert_eq!(read(Shape::Plain, &[]), Ok(Carried::default()));
		for (shape, own) in [
			(Shape::Selected, &[&chosen][..]),
			(Shape::Receipted, &[&chosen, &third]),
			(Shape::Correlated, &[&chosen, &third]),
		] {
			assert_eq!(
				read(shape, own).map(previews),
				Ok((1, LineLinks::default())),
				"{shape:?}"
			);
			let with: Vec<_> = own.iter().copied().chain(&links).collect();
			assert_eq!(
				read(shape, &with).map(previews),
				Ok((1, LineLinks::fixture())),
				"{shape:?}"
			);
			// A count the verb does not take, on either side of its own.
			for rest in [&own[..own.len() - 1], &with[..with.len() - 1]] {
				assert_eq!(read(shape, rest), Err(Invalid::Fields), "{shape:?}");
			}
			let more: Vec<_> = with.iter().copied().chain([&third]).collect();
			assert_eq!(read(shape, &more), Err(Invalid::Fields), "{shape:?}");
		}
		// The plain verb takes no links, and only a receipted post may say
		// `false` for no selection.
		assert_eq!(read(Shape::Plain, &[&links[0], &links[1]]), Err(Invalid::Fields));
		let none = Value::Boolean(false);
		assert_eq!(
			read(Shape::Receipted, &[&none, &third, &links[0], &links[1]]).map(previews),
			Ok((0, LineLinks::fixture()))
		);
		let shape = open_graph::SelectionError::Shape;
		assert_eq!(read(Shape::Correlated, &[&none, &third]), Err(Invalid::Previews(shape)));
		assert_eq!(
			read(Shape::Selected, &[&text(r#"["https://example.org/"]"#)]),
			Err(Invalid::Previews(open_graph::SelectionError::Target))
		);
		// Links that do not read refuse the post, and nothing of it is said.
		use links::Invalid as Link;
		for (broken, why) in [
			([&links[0], &text("[")], Link::Shape),
			([&links[0], &Value::Integer(4)], Link::Shape),
			(
				[&links[0], &text(r#"[["transcript","https://example.com/"]]"#)],
				Link::LinkShape,
			),
		] {
			assert_eq!(
				read(Shape::Selected, &[&chosen, broken[0], broken[1]]),
				Err(Invalid::Links(why)),
				"{broken:?}"
			);
		}
		// A pair no verb takes, a pair out of order, and a repeat are no line.
		for broken in [
			[&links[1], &links[0]],
			[&text("line-links-v2"), &links[1]],
			[&text("later-v1"), &links[1]],
		] {
			assert_eq!(
				read(Shape::Selected, &[&chosen, broken[0], broken[1]]),
				Err(Invalid::Fields),
				"{broken:?}"
			);
		}
		for rest in [
			vec![&place_tag, &place, &links[0], &links[1]],
			vec![&act_tag, &act, &place_tag, &place],
			vec![&place_tag, &place, &place_tag, &place],
			vec![
				&links[0], &links[1], &place_tag, &place, &act_tag, &act, &links[0], &links[1],
			],
		] {
			let rest: Vec<_> = [&chosen].into_iter().chain(rest).collect();
			assert_eq!(read(Shape::Selected, &rest), Err(Invalid::Fields), "{rest:?}");
		}
		// A place and an act each follow the links, and take what they read.
		let all = [&chosen, &links[0], &links[1], &place_tag, &place, &act_tag, &act];
		let carried = read(Shape::Selected, &all).unwrap();
		assert_eq!((carried.place, carried.act), (Place::In(WORD), Some(thread_act())));
		let carried = read(Shape::Selected, &[&chosen, &place_tag, &place]).unwrap();
		assert_eq!((carried.place, carried.act), (Place::In(WORD), None));
		let carried = read(Shape::Selected, &[&chosen, &act_tag, &act]).unwrap();
		assert_eq!((carried.place, carried.act), (Place::Main, Some(thread_act())));
		// A place or an act that does not read refuses the post.
		for (value, why) in [("opens:short", place::Invalid::Word), ("main", place::Invalid::Shape)] {
			assert_eq!(
				read(Shape::Selected, &[&chosen, &place_tag, &text(value)]),
				Err(Invalid::Place(why)),
				"{value}"
			);
		}
		assert_eq!(
			read(Shape::Selected, &[&chosen, &place_tag, &Value::Integer(1)]),
			Err(Invalid::Place(place::Invalid::Shape))
		);
		for (value, why) in [
			(r#"["ocapn://a/s/b","kill",""]"#, act::Invalid::Verb),
			(r#"["https://a/s/b","stop",""]"#, act::Invalid::On),
			("[]", act::Invalid::Shape),
		] {
			assert_eq!(
				read(Shape::Selected, &[&chosen, &act_tag, &text(value)]),
				Err(Invalid::Act(why)),
				"{value}"
			);
		}
	}
}
