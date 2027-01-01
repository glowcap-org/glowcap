//! Room membership callbacks above CapTP. Only admitted attachments retain
//! capabilities. The binding retains custody of every original argument.
use super::{
	ArgumentView,
	attachment::{self, Attachment, AttachmentArgument},
	author::Author,
	authority::Kind,
	line::MAX_LINE_BYTES,
	message::LineMarker,
	policy::RoomPolicy,
};
use alloc::string::String;
pub mod metadata;
pub mod queue;
use metadata::{Facts, Metadata, Presence};

pub use crate::protocol_data::{
	MEMBERSHIP_ENDED as ENDED, NOTIFY, ROOM_AUTHORITY_CHANGED as AUTHORITY_CHANGED,
	ROOM_POLICY_CHANGED as POLICY_CHANGED, ROOM_SENDER as ROOM,
};
/// The longest name a room grants. A longer one is refused, never truncated.
pub const MAX_NICK: usize = crate::protocol_data::MAX_MEMBER_NAME_UTF16;
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
	Method,
	Ended,
	Authority,
	Policy,
	Typing,
	Line,
}
impl core::fmt::Display for Refusal {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		f.write_str(match self {
			Self::Method => "a room inbox accepts only notify",
			Self::Ended => "membership-ended notify takes one reason",
			Self::Authority => "room-authority-changed notify takes an authority kind, identity, and claimability",
			Self::Policy => "room-policy notify takes three policy modes",
			Self::Typing => "typing notify takes a valid member name and one boolean",
			Self::Line => "a room line needs a valid sender and text of at most 8192 bytes",
		})
	}
}
impl core::error::Error for Refusal {}
/// The names a line addresses a whole room by. Mentions understand every one,
/// completion proposes two of them, and granting a name reserves all of them,
/// so these words never become people.
pub const ROOM_MENTIONS: &[&str] = crate::protocol_data::RESERVED_MEMBER_NAMES;
pub fn addresses_everyone(name: &str) -> bool {
	ROOM_MENTIONS.iter().any(|reserved| name.eq_ignore_ascii_case(reserved))
}
pub fn valid_nick(nick: &str) -> bool {
	nick_refusal(nick).is_none()
}

/// The name a subscription asks for. An empty one asks for none, and its
/// member watches the room without appearing in it.
pub fn requested_nick(nick: &str) -> Result<Option<&str>, InvalidNick> {
	match nick_refusal(nick) {
		None => Ok(Some(nick)),
		Some(InvalidNick::Empty) => Ok(None),
		Some(invalid) => Err(invalid),
	}
}

/// The form Rooms compares nicknames in. Two names with one lowercase form
/// are one name, so the directory registers it once and a room seats it
/// once.
pub fn nick_key(nick: &str) -> String {
	nick.to_lowercase()
}

/// Whether Rooms treats two nicknames as one name.
pub fn same_nick(left: &str, right: &str) -> bool {
	nick_key(left) == nick_key(right)
}

/// Why Rooms will not answer to a name. `Display` is the exact line.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum InvalidNick {
	Empty,
	/// Over `MAX_NICK` UTF-16 units.
	TooLong,
	/// "room", the name the room itself speaks under.
	RoomsOwnVoice,
	/// One of the names that address everyone in a room.
	AddressesEveryone(String),
	/// A control or text-direction character.
	ControlOrDirection,
}
impl InvalidNick {
	/// The failure code a peer reads. A missing name is told apart from one
	/// that was refused, so a page can ask for the first and explain the
	/// second.
	pub const fn code(&self) -> crate::failure::FailureCode {
		match self {
			Self::Empty => crate::failure::FailureCode::NickNeeded,
			Self::TooLong => crate::failure::FailureCode::NickTooLong,
			_ => crate::failure::FailureCode::NickNotAllowed,
		}
	}
}
impl core::fmt::Display for InvalidNick {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		match self {
			Self::Empty => f.write_str("a name may not be empty"),
			Self::TooLong => write!(f, "a name may be at most {MAX_NICK} characters"),
			Self::RoomsOwnVoice => f.write_str("the name \"room\" is the room's own voice"),
			Self::AddressesEveryone(nick) => write!(f, "the name \"{nick}\" addresses everyone in a room"),
			Self::ControlOrDirection => f.write_str("a name may not contain control or text-direction characters"),
		}
	}
}
impl core::error::Error for InvalidNick {}
impl From<InvalidNick> for String {
	fn from(invalid: InvalidNick) -> Self {
		alloc::string::ToString::to_string(&invalid)
	}
}

/// Why Rooms will not answer to `nick`, or `None` when it will. A room grants
/// a name, the directory registers one, and a member offers an inbox to one.
/// All three hand out the same thing, so one answer serves all three. The
/// room speaks under "room", drawn as its own voice, and the rest of the
/// room-wide vocabulary addresses everyone at once. A member wearing one could
/// never be addressed apart from the room.
pub fn nick_refusal(nick: &str) -> Option<InvalidNick> {
	if nick.is_empty() {
		return Some(InvalidNick::Empty);
	}
	if !metadata::bounded(nick, MAX_NICK) {
		return Some(InvalidNick::TooLong);
	}
	if nick.eq_ignore_ascii_case("room") {
		return Some(InvalidNick::RoomsOwnVoice);
	}
	if addresses_everyone(nick) {
		return Some(InvalidNick::AddressesEveryone(nick.into()));
	}
	// A granted name flows unescaped into every reader's display; a control
	// character is an escape injected there, and a direction override is one
	// name worn to look like another.
	if crate::text::carries_control_or_direction(nick) {
		return Some(InvalidNick::ControlOrDirection);
	}
	None
}
#[derive(Debug)]
pub struct Message<T, C> {
	pub from: T,
	pub text: T,
	pub metadata: Option<Metadata<T>>,
	pub marker: Option<LineMarker>,
	pub previews: crate::open_graph::Selection,
	pub links: super::links::LineLinks,
	/// Where the line was said and what it does, held behind one pointer
	/// because most lines say neither.
	pub thread: Option<alloc::boxed::Box<Thread>>,
	pub attachments: alloc::boxed::Box<[Attachment<C>]>,
}
/// Where a line was said and the act it performs, only in a thread.
#[derive(Debug, Default)]
pub struct Thread {
	pub place: super::place::Place,
	pub act: Option<super::act::Act>,
}
impl Thread {
	/// What a line that names a place or an act holds, and nothing for one that
	/// names neither.
	pub fn of(place: super::place::Place, act: Option<super::act::Act>) -> Option<alloc::boxed::Box<Self>> {
		(place != super::place::Place::Main || act.is_some()).then(|| alloc::boxed::Box::new(Self { place, act }))
	}
}
impl<T, C> Message<T, C> {
	/// Where the line was said, which is the main stream when it names no thread.
	pub fn place(&self) -> super::place::Place {
		self.thread
			.as_ref()
			.map_or(super::place::Place::Main, |thread| thread.place)
	}
	/// The act the line performs, only in a thread.
	pub fn act(&self) -> Option<&super::act::Act> {
		self.thread.as_ref().and_then(|thread| thread.act.as_ref())
	}
	pub fn map<U>(self, mut f: impl FnMut(T) -> U) -> Message<U, C> {
		Message {
			from: f(self.from),
			text: f(self.text),
			metadata: self.metadata.map(|value| value.map(f)),
			marker: self.marker,
			previews: self.previews,
			links: self.links,
			thread: self.thread,
			attachments: self.attachments,
		}
	}
	pub fn arrived(&self) -> bool {
		self.facts().is_some_and(|f| f.listed.is_some()) || matches!(self.presence(), Some(Presence::Roster { .. }))
	}
	pub fn presence(&self) -> Option<&Presence<T>> {
		match &self.metadata {
			Some(Metadata::Presence(value)) => Some(value),
			_ => None,
		}
	}
	pub fn facts(&self) -> Option<&Facts<T>> {
		match &self.metadata {
			Some(Metadata::Facts(value)) => Some(value),
			_ => None,
		}
	}
}
impl<C> Message<&str, C> {
	pub fn into_owned(self) -> Message<String, C> {
		self.map(String::from)
	}
}
pub enum Notice<'a, C> {
	ThreadPublicationsChanged,
	AuthorPresenceChanged,
	Ended(&'a str),
	Authority {
		kind: Kind,
		token: &'a str,
		claimable: bool,
	},
	Policy(RoomPolicy),
	Typing {
		name: &'a str,
		on: bool,
	},
	Occupancy {
		listed: bool,
		claimable: Option<bool>,
	},
	Line(Message<&'a str, C>),
}
pub fn read<'a, A: AttachmentArgument>(verb: &str, args: &'a [A]) -> Result<Notice<'a, A::Capability>, Refusal> {
	read_with_author(verb, args).map(|(notice, _)| notice)
}

/// Read the comparison identity beside the notice. Inbox queues that only
/// display the line keep their existing row size.
pub fn read_with_author<'a, A: AttachmentArgument>(
	verb: &str,
	args: &'a [A],
) -> Result<(Notice<'a, A::Capability>, Option<Author>), Refusal> {
	if verb != NOTIFY {
		return Err(Refusal::Method);
	}
	let text = |at: usize| args.get(at).and_then(ArgumentView::text);
	let boolean = |at: usize| args.get(at).and_then(ArgumentView::boolean);
	let prefix = || text(0) == Some("room") && text(1) == Some("");
	let notice = match text(2) {
		Some(super::threads::PUBLICATIONS_CHANGED) if args.len() == 3 && prefix() => Notice::ThreadPublicationsChanged,
		Some(super::author::PRESENCE_CHANGED) if args.len() == 3 && prefix() => Notice::AuthorPresenceChanged,
		Some(ENDED) => {
			if args.len() != 3 || text(0) != Some("room") {
				return Err(Refusal::Ended);
			}
			Notice::Ended(text(1).filter(|s| !s.is_empty()).ok_or(Refusal::Ended)?)
		}
		Some(AUTHORITY_CHANGED) => {
			if args.len() != 6 || !prefix() {
				return Err(Refusal::Authority);
			}
			let kind = text(3).and_then(Kind::parse).ok_or(Refusal::Authority)?;
			Notice::Authority {
				kind,
				token: text(4).filter(|s| !s.is_empty()).ok_or(Refusal::Authority)?,
				claimable: boolean(5).ok_or(Refusal::Authority)?,
			}
		}
		Some(POLICY_CHANGED) => {
			if args.len() != 6 || !prefix() {
				return Err(Refusal::Policy);
			}
			let modes = [text(3), text(4), text(5)];
			let [Some(a), Some(b), Some(c)] = modes else {
				return Err(Refusal::Policy);
			};
			Notice::Policy(RoomPolicy::parse(&[a, b, c]).ok_or(Refusal::Policy)?)
		}
		Some(crate::protocol_data::TYPING) => {
			if args.len() != 5 || !prefix() {
				return Err(Refusal::Typing);
			}
			Notice::Typing {
				name: text(3).filter(|s| valid_nick(s)).ok_or(Refusal::Typing)?,
				on: boolean(4).ok_or(Refusal::Typing)?,
			}
		}
		_ => {
			let from = text(0).filter(|s| *s == ROOM || valid_nick(s)).ok_or(Refusal::Line)?;
			let text = text(1).filter(|s| s.len() <= MAX_LINE_BYTES).ok_or(Refusal::Line)?;
			let mut metadata = metadata::read(args);
			if text.is_empty()
				&& let Some(Metadata::Facts(facts)) = &metadata
				&& let Some(listed) = facts.listed
			{
				return Ok((
					Notice::Occupancy {
						listed,
						claimable: boolean(3),
					},
					None,
				));
			}
			let marker = LineMarker::read(args);
			let (attachments, extension) = attachment::read_prefix(args, if marker.is_some() { 4 } else { 2 });
			// Presence and room facts have their own arguments after the text.
			let tail = if metadata.is_some() {
				super::tail::Tail::default()
			} else {
				super::tail::Tail::read(text, args.get(extension..).unwrap_or_default()).map_err(|_| Refusal::Line)?
			};
			if let Some(operation) = tail.operation {
				metadata = Some(Metadata::Operation(operation));
			}
			let line = Message {
				from,
				text,
				metadata,
				marker,
				previews: tail.previews,
				links: tail.links,
				thread: Thread::of(tail.place, tail.act),
				attachments: attachments.into_boxed_slice(),
			};
			return Ok((Notice::Line(line), tail.author));
		}
	};
	Ok((notice, None))
}

#[cfg(test)]
mod tests {
	use super::{Metadata, Notice, nick_refusal, read};
	use crate::room::{correlation, links, test_value::Value};
	use alloc::{
		string::{String, ToString},
		vec,
		vec::Vec,
	};

	/// The previews, the links, and the operation a reader takes from a line
	/// that carries `tail` after its text.
	fn tail(tail: &[&str]) -> (usize, usize, Option<String>) {
		let args: Vec<Value> = ["Ada", "see https://example.com/"]
			.iter()
			.chain(tail)
			.map(|text| Value::Text((*text).into()))
			.collect();
		let Ok(Notice::Line(message)) = read(super::NOTIFY, &args) else {
			panic!("a line stays a line whatever follows it");
		};
		assert_eq!((message.from, message.text), ("Ada", "see https://example.com/"));
		let operation = match message.metadata {
			Some(Metadata::Operation(operation)) => Some(operation.into()),
			_ => None,
		};
		(message.previews.urls().len(), message.links.links().len(), operation)
	}

	#[test]
	fn a_reader_takes_the_parts_of_a_tail_it_knows_in_their_order() {
		let previews = [crate::open_graph::WIRE_TAG, r#"["https://example.com/"]"#];
		let encoded = links::LineLinks::fixture().encode();
		let linked = [links::WIRE_TAG, &encoded];
		let operation = [correlation::TAG, "0123456789abcdef0123456789abcdef"];
		assert!(correlation::valid(operation[1]));
		fn joined<'a>(parts: &[&[&'a str]]) -> Vec<&'a str> {
			parts.concat()
		}
		assert_eq!(tail(&[]), (0, 0, None));
		assert_eq!(tail(&previews), (1, 0, None));
		assert_eq!(tail(&operation), (0, 0, None));
		assert_eq!(tail(&linked), (0, 1, None));
		assert_eq!(tail(&joined(&[&previews, &linked])), (1, 1, None));
		assert_eq!(
			tail(&joined(&[&previews, &linked, &operation])),
			(1, 1, Some(operation[1].into()))
		);
		assert_eq!(
			tail(&joined(&[&previews, &operation])),
			(1, 0, Some(operation[1].into()))
		);
		// A part whose value is not valid is absent, and the others stand.
		let broken = [links::WIRE_TAG, r#"[["transcript","https://example.com"]]"#];
		assert_eq!(tail(&joined(&[&previews, &broken])), (1, 0, None));
		assert_eq!(
			tail(&joined(&[&previews, &linked, &[correlation::TAG, ""]])),
			(1, 1, None)
		);
		// Unknown extension pairs retain recognized parts, including placement.
		assert_eq!(tail(&joined(&[&previews, &linked, &["later-v1", "x"]])), (1, 1, None));
		for broken in [joined(&[&linked, &previews]), joined(&[&previews, &[links::WIRE_TAG]])] {
			let args: Vec<_> = ["Ada", "see https://example.com/"]
				.into_iter()
				.chain(broken)
				.map(|text| Value::Text(text.into()))
				.collect();
			assert!(read(super::NOTIFY, &args).is_err());
		}
	}

	#[test]
	fn room_notices_never_demote_stated_placement_to_main() {
		use crate::room::{
			author,
			place::{self, Place, ThreadWord},
		};
		let word = ThreadWord::from_bits(1);
		let author = author::Author::parse("01000000000000000000000000000000").unwrap();
		let prefix = || vec![Value::Text("Ada".into()), Value::Text("hello".into())];
		for place in [Place::Main, Place::Opens(word), Place::In(word)] {
			let mut args = prefix();
			if let Some(encoded) = place.encode() {
				args.extend([Value::Text(place::WIRE_TAG.into()), Value::Text(encoded)]);
			}
			args.extend([
				Value::Text(author::LINE_TAG.into()),
				Value::Text(author.to_string()),
				Value::Text("future-v1".into()),
				Value::Text("value".into()),
			]);
			let (Notice::Line(line), heard) = super::read_with_author(super::NOTIFY, &args).unwrap() else {
				panic!("a valid placed line is a line");
			};
			assert_eq!(line.place(), place);
			assert_eq!(heard, Some(author));
		}
		for value in [
			Value::Text("in:short".into()),
			Value::Text("future:place".into()),
			Value::Boolean(false),
		] {
			let mut args = prefix();
			args.extend([Value::Text(place::WIRE_TAG.into()), value]);
			assert!(read(super::NOTIFY, &args).is_err());
		}
		let mut args = prefix();
		args.extend([
			Value::Text(author::LINE_TAG.into()),
			Value::Text("not-an-author".into()),
		]);
		assert!(super::read_with_author(super::NOTIFY, &args).unwrap().1.is_none());
	}

	#[test]
	fn malformed_presence_keeps_the_rooms_words() {
		use crate::room::test_value::Value;

		for tag in ["join", "leave", "offline"] {
			let args = ["room", "An update from the room", tag, ""].map(|part| Value::Text(part.into()));
			let super::Notice::Line(line) = super::read(super::NOTIFY, &args).unwrap() else {
				panic!("expected a readable line");
			};
			assert_eq!(line.text, "An update from the room");
			assert!(line.presence().is_none());
		}
	}

	#[test]
	fn a_name_with_a_control_or_direction_character_is_refused() {
		for nick in ["Eve\u{61c}", "Eve\u{7}", "\u{202e}evE"] {
			assert_eq!(
				nick_refusal(nick),
				Some(super::InvalidNick::ControlOrDirection),
				"{nick:?}"
			);
		}
		assert_eq!(nick_refusal("Ève"), None);
	}
}
