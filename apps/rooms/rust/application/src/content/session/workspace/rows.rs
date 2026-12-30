//! The directory and room rows of the intent: what a session asked to hold
//! in each directory and each room, and the custody coordinates it holds
//! there. A row's methods answer what its coordinates mean for membership.
use super::{Conversation, Field, Id, Intent, Reconnect, RoomKind, Standing, custody, custody::FieldKey};
use crate::{
	directory::registration::NicknameAllocation,
	fields::{List, Text},
	room::policy::MembershipKind,
};
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct Directory {
	pub id: Id,
	pub access: FieldKey<custody::DirectoryAccess>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub name: Option<FieldKey<custody::DirectoryName>>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub source: Option<FieldKey<custody::SessionAccess>>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub inbox: Option<FieldKey<custody::DirectoryInbox>>,
	pub home: bool,
	pub nick: Text<32>,
	/// Registration output never replaces the user's requested nickname.
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub assigned_nick: Option<Text<32>>,
	pub nick_allocation: NicknameAllocation,
	pub standing: Option<Standing>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct Room {
	pub kind: RoomKind,
	pub id: Id,
	pub directory: Id,
	pub name: Text<32, true>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub source: Option<FieldKey<custody::SessionAccess>>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub inbox: Option<FieldKey<custody::RoomInbox>>,
	pub access: Option<FieldKey<custody::RoomAccess>>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub accepted: Option<FieldKey<custody::AcceptedAccess>>,
	/// Public membership reopens this exact publication through its retained
	/// directory authority. An accepted visit is connection-lived, not a durable
	/// entrance, and a display name cannot select a replacement publication.
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub public_entry: Option<PublicEntry>,
	/// Descriptive public generation, retained when its entrance becomes a link.
	/// Dispatch still requires separately held directory or room authority.
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub publication: Option<Text<128, true>>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub seat: Option<FieldKey<custody::RoomSeat>>,
	/// What the room lets the held seat do. It arrives and leaves with `seat`.
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub seat_kind: Option<MembershipKind>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub subject: Option<FieldKey<custody::RoomSubject>>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub files: Option<FieldKey<custody::RoomFiles>>,
	#[serde(
		default,
		deserialize_with = "crate::fields::object_list",
		skip_serializing_if = "List::is_empty"
	)]
	pub lines: List<PostedLine, 256>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub moderator: Option<FieldKey<custody::RoomAccess>>,
	pub control: Option<FieldKey<custody::RoomControl>>,
	pub reconnect: Reconnect,
	#[serde(default, skip_serializing_if = "crate::room::profile::MemberProfile::is_empty")]
	pub profile: crate::room::profile::MemberProfile,
	#[serde(default, skip_serializing_if = "crate::room::audience::Audience::is_empty")]
	pub audience: crate::room::audience::Audience,
	pub standing: Option<Standing>,
	pub draft: Field,
	#[serde(default, skip_serializing_if = "List::is_empty")]
	pub thread_drafts: super::ThreadDrafts,
}

impl Directory {
	/// A requested nickname held through an initiating source is registered by
	/// this session's directory membership.
	pub fn registers(&self) -> bool {
		self.source.is_some() && self.nick.text().as_str().is_some_and(|nick| !nick.is_empty())
	}
	/// Whether two views of one directory introduce under the same contact: the
	/// row, its access, its initiating source, and its registered name and
	/// inbox. Standing and nickname choices may change freely between them.
	pub fn same_contact(&self, other: &Self) -> bool {
		self.id == other.id
			&& self.access == other.access
			&& self.source == other.source
			&& self.name == other.name
			&& self.inbox == other.inbox
	}
	/// Clear what a lost connection held: the registered name, the nickname
	/// the directory assigned, and the inbox.
	pub fn retire_connection(&mut self) {
		self.name = None;
		self.assigned_nick = None;
		self.inbox = None;
	}
}
impl Intent {
	/// The room row named by a conversation id.
	pub fn room(&self, id: &str) -> Option<&Room> {
		self.conversations.as_slice().iter().find_map(|row| match row {
			Conversation::Room(room) if room.id.text().as_str() == Some(id) => Some(room.as_ref()),
			_ => None,
		})
	}
}
impl Room {
	/// A handed or offered entrance gives this room no management authority.
	pub fn invited(
		id: Id,
		directory: Id,
		name: Text<32, true>,
		access: FieldKey<custody::RoomAccess>,
		source: Option<FieldKey<custody::SessionAccess>>,
	) -> Self {
		Self {
			kind: RoomKind::Room,
			id,
			directory,
			name,
			source,
			inbox: None,
			access: Some(access),
			accepted: None,
			public_entry: None,
			publication: None,
			seat: None,
			seat_kind: None,
			subject: None,
			files: None,
			lines: Default::default(),
			moderator: None,
			control: None,
			reconnect: Reconnect::Requested,
			profile: Default::default(),
			audience: Default::default(),
			standing: None,
			draft: Default::default(),
			thread_drafts: Default::default(),
		}
	}

	/// Clear what a lost connection held: the seat, the subject and files it
	/// carried, the inbox, and the lines posted through it. The entrance,
	/// control, and reconnect choice stay.
	pub fn retire_connection(&mut self) {
		self.retire_seat();
		self.lines = Default::default();
	}
	/// Clear the seat this session gave up and what came with it. The lines
	/// posted from it stay, because the server changes a line for whoever
	/// holds it, seated or not.
	pub fn retire_seat(&mut self) {
		self.seat = None;
		self.seat_kind = None;
		self.subject = None;
		self.files = None;
		self.inbox = None;
	}
	/// The one coordinate through which this row is entered: its link, its
	/// accepted visit, or its public entry. A row with no entrance or several
	/// has none.
	pub fn entrance(&self) -> Option<custody::Coordinate> {
		match (self.access, self.accepted, self.public_entry.as_ref()) {
			(Some(key), None, None) => Some(custody::Coordinate::new(custody::Role::RoomAccess, key)),
			(None, Some(key), None) => Some(custody::Coordinate::new(custody::Role::AcceptedAccess, key)),
			(None, None, Some(entry)) => Some(custody::Coordinate::new(custody::Role::DirectoryAccess, entry.access)),
			_ => None,
		}
	}
	/// The coordinate a link command targets: the held manager link when the
	/// row has one, otherwise its entrance.
	pub fn link_target(&self) -> Option<custody::Coordinate> {
		match self.control {
			Some(key) => Some(custody::Coordinate::new(custody::Role::RoomControl, key)),
			None => self.entrance(),
		}
	}
	/// Keep an independently held seat. Otherwise join only by explicit intent.
	/// Room visibility is learned from the upstream policy, never this choice.
	pub fn requests_membership(&self) -> bool {
		self.seat.is_some() || self.reconnect != Reconnect::Manual
	}
	pub fn has_entrance(&self) -> bool {
		self.entrance().is_some()
	}
	/// Whether a membership realized through the entrance `access`,
	/// `accepted`, `public_entry` still stands in this row. A held seat
	/// outlives two entrance changes: the link it came in by dropped, and a
	/// link taken by a member who can already post, which becomes the way back
	/// in on the next connection. A seat that cannot post is taken again
	/// through the link, which may let its holder. A link replaced by another
	/// link does not stand: the membership is realized again through the new
	/// link, which fences the replaced link's callback.
	pub fn stands_through(
		&self,
		access: Option<FieldKey<custody::RoomAccess>>,
		accepted: Option<FieldKey<custody::AcceptedAccess>>,
		public_entry: Option<&PublicEntry>,
	) -> bool {
		let same_entrance = self.accepted == accepted && self.public_entry.as_ref() == public_entry;
		if same_entrance && self.access == access {
			return true;
		}
		let link_dropped = same_entrance && access.is_some() && self.access.is_none();
		let link_taken = access.is_none()
			&& self.access.is_some()
			&& self.accepted.is_none()
			&& self.public_entry.is_none()
			&& self.posts();
		self.seat.is_some() && (link_dropped || link_taken)
	}
	/// Whether the seat held here lets its holder post.
	fn posts(&self) -> bool {
		self.seat.is_some() && self.seat_kind == Some(MembershipKind::Participant)
	}
	/// Take `access`, another way into the room this row already is, and ask to
	/// be in it. One that is not known to be a `lasting` link does not replace
	/// the way in of a member who can already post.
	pub fn enter_through(&mut self, access: FieldKey<custody::RoomAccess>, lasting: bool) {
		self.reconnect = Reconnect::Requested;
		if lasting || !self.posts() {
			self.access = Some(access);
			self.accepted = None;
			self.public_entry = None;
		}
	}
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PublicEntry {
	pub access: FieldKey<custody::DirectoryAccess>,
}

/// A display identity selects an already held line actor in this conversation.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PostedLine {
	pub id: crate::session::state::SafeInteger,
	pub handle: FieldKey<custody::Line>,
}

#[cfg(test)]
mod tests {
	use super::*;
	use core::num::NonZeroU64;

	fn key<T>(slot: u64) -> FieldKey<T> {
		FieldKey::new(NonZeroU64::new(slot).unwrap(), NonZeroU64::MIN)
	}
	fn room(access: Option<FieldKey<custody::RoomAccess>>, seat: Option<FieldKey<custody::RoomSeat>>) -> Room {
		serde_json::from_value(serde_json::json!({
			"kind": "room", "id": "c", "directory": "d", "name": "n", "access": access, "seat": seat,
			"reconnect": "requested", "standing": null, "draft": "",
		}))
		.unwrap()
	}

	#[test]
	fn a_held_seat_stands_through_a_taken_link_and_not_a_replaced_one() {
		let mut seated = room(Some(key(2)), Some(key(3)));
		seated.seat_kind = Some(MembershipKind::Participant);
		assert!(seated.stands_through(Some(key(2)), None, None), "the same entrance");
		assert!(
			seated.stands_through(None, None, None),
			"a link taken while standing by name"
		);
		assert!(
			room(None, Some(key(3))).stands_through(Some(key(2)), None, None),
			"the link it came in by dropped"
		);
		assert!(
			!seated.stands_through(Some(key(1)), None, None),
			"a replaced link is realized again"
		);
		assert!(
			!room(Some(key(2)), None).stands_through(None, None, None),
			"no seat, no membership to keep"
		);
		seated.seat_kind = Some(MembershipKind::Observer);
		assert!(
			!seated.stands_through(None, None, None),
			"a reader who takes a link is seated again through it"
		);
	}

	#[test]
	fn an_invitation_keeps_the_way_in_of_a_member_who_posts() {
		let mut posting = room(Some(key(2)), Some(key(3)));
		posting.seat_kind = Some(MembershipKind::Participant);
		posting.enter_through(key(5), false);
		assert_eq!(posting.access, Some(key(2)));
		posting.enter_through(key(5), true);
		assert_eq!(posting.access, Some(key(5)), "a link always becomes the way in");
		let mut reading = room(Some(key(2)), Some(key(3)));
		reading.seat_kind = Some(MembershipKind::Observer);
		reading.reconnect = Reconnect::Watching;
		reading.enter_through(key(5), false);
		assert_eq!(
			(reading.access, reading.reconnect),
			(Some(key(5)), Reconnect::Requested)
		);
	}
}
