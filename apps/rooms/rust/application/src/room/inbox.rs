//! Room membership callbacks above CapTP. Only admitted attachments retain
//! capabilities. The binding retains custody of every original argument.
use super::{
	ArgumentView,
	attachment::{self, Attachment, AttachmentArgument},
	line::MAX_LINE_BYTES,
	message::LineMarker,
	policy::RoomPolicy,
	stewardship::Kind,
};
use alloc::{string::String, vec::Vec};
pub mod metadata;
pub mod queue;
use metadata::{Facts, Metadata, Presence};

pub use crate::protocol_data::{
	MEMBERSHIP_ENDED as ENDED, NOTIFY, ROOM_AUTHORITY_CHANGED as AUTHORITY_CHANGED,
	ROOM_POLICY_CHANGED as POLICY_CHANGED, ROOM_SENDER as ROOM,
};
/// The sender name of a line the room itself says: an announcement, never a
/// member's message, and drawn as a system line.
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
pub const ROOM_MENTIONS: &[&str] = crate::protocol_data::RESERVED_MEMBER_NAMES;
pub fn addresses_everyone(name: &str) -> bool {
	ROOM_MENTIONS.iter().any(|reserved| name.eq_ignore_ascii_case(reserved))
}
pub fn valid_nick(nick: &str) -> bool {
	nick_refusal(nick).is_none()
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

/// Why Rooms will not answer to `nick`, or `None` when it will. A room grants
/// a name, the directory registers one, and a member offers an inbox to one.
/// All three hand out the same thing, so one answer serves all three. The
/// room speaks under "room", drawn as its own voice, and the rest of the
/// room-wide vocabulary addresses everyone at once. A member wearing one could
/// never be addressed apart from the room.
pub fn nick_refusal(nick: &str) -> Option<alloc::string::String> {
	use alloc::format;
	if nick.is_empty() {
		return Some("a name may not be empty".into());
	}
	if !metadata::bounded(nick, MAX_NICK) {
		return Some(format!("a name may be at most {MAX_NICK} characters"));
	}
	if nick.eq_ignore_ascii_case("room") {
		return Some("the name \"room\" is the room's own voice".into());
	}
	if addresses_everyone(nick) {
		return Some(format!("the name \"{nick}\" addresses everyone in a room"));
	}
	// A granted name flows unescaped into every reader's display; a control
	// character is an escape injected there, and a direction override is one
	// name worn to look like another.
	if crate::text::carries_control_or_direction(nick) {
		return Some("a name may not contain control or text-direction characters".into());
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
	pub attachments: Vec<Attachment<C>>,
}
impl<T, C> Message<T, C> {
	pub fn map<U>(self, mut f: impl FnMut(T) -> U) -> Message<U, C> {
		Message {
			from: f(self.from),
			text: f(self.text),
			metadata: self.metadata.map(|value| value.map(f)),
			marker: self.marker,
			previews: self.previews,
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
	if verb != NOTIFY {
		return Err(Refusal::Method);
	}
	let text = |at: usize| args.get(at).and_then(ArgumentView::text);
	let boolean = |at: usize| args.get(at).and_then(ArgumentView::boolean);
	let prefix = || text(0) == Some("room") && text(1) == Some("");
	match text(2) {
		Some(ENDED) => {
			if args.len() != 3 || text(0) != Some("room") {
				return Err(Refusal::Ended);
			}
			Ok(Notice::Ended(text(1).filter(|s| !s.is_empty()).ok_or(Refusal::Ended)?))
		}
		Some(AUTHORITY_CHANGED) => {
			if args.len() != 6 || !prefix() {
				return Err(Refusal::Authority);
			}
			let kind = text(3).and_then(Kind::parse).ok_or(Refusal::Authority)?;
			Ok(Notice::Authority {
				kind,
				token: text(4).filter(|s| !s.is_empty()).ok_or(Refusal::Authority)?,
				claimable: boolean(5).ok_or(Refusal::Authority)?,
			})
		}
		Some(POLICY_CHANGED) => {
			if args.len() != 6 || !prefix() {
				return Err(Refusal::Policy);
			}
			let modes = [text(3), text(4), text(5)];
			let [Some(a), Some(b), Some(c)] = modes else {
				return Err(Refusal::Policy);
			};
			Ok(Notice::Policy(RoomPolicy::parse(&[a, b, c]).ok_or(Refusal::Policy)?))
		}
		Some(crate::protocol_data::TYPING) => {
			if args.len() != 5 || !prefix() {
				return Err(Refusal::Typing);
			}
			Ok(Notice::Typing {
				name: text(3).filter(|s| valid_nick(s)).ok_or(Refusal::Typing)?,
				on: boolean(4).ok_or(Refusal::Typing)?,
			})
		}
		_ => {
			let from = text(0).filter(|s| *s == ROOM || valid_nick(s)).ok_or(Refusal::Line)?;
			let text = text(1).filter(|s| s.len() <= MAX_LINE_BYTES).ok_or(Refusal::Line)?;
			let mut metadata = metadata::read(args);
			if text.is_empty()
				&& let Some(Metadata::Facts(facts)) = &metadata
				&& let Some(listed) = facts.listed
			{
				return Ok(Notice::Occupancy {
					listed,
					claimable: boolean(3),
				});
			}
			let marker = LineMarker::read(args);
			let (attachments, extension) = attachment::read_prefix_with_end(args, if marker.is_some() { 4 } else { 2 });
			let mut previews = crate::open_graph::Selection::read_suffix(text, args, extension);
			// Only a line's preview envelope can carry a correlation suffix.
			// Room facts and roster names may include the same words.
			if args.len() == extension + 4
				&& args.get(extension).and_then(ArgumentView::text) == Some(crate::open_graph::WIRE_TAG)
				&& args.get(extension + 2).and_then(ArgumentView::text) == Some(super::correlation::TAG)
				&& let Some(operation) = args
					.get(extension + 3)
					.and_then(ArgumentView::text)
					.filter(|value| super::correlation::valid(value))
			{
				metadata = Some(Metadata::Operation(operation));
				previews = crate::open_graph::Selection::read_suffix(text, &args[..extension + 2], extension);
			}
			Ok(Notice::Line(Message {
				from,
				text,
				metadata,
				marker,
				previews,
				attachments,
			}))
		}
	}
}

#[cfg(test)]
mod tests {
	use super::nick_refusal;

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
				nick_refusal(nick).as_deref(),
				Some("a name may not contain control or text-direction characters"),
				"{nick:?}"
			);
		}
		assert_eq!(nick_refusal("Ève"), None);
	}
}
