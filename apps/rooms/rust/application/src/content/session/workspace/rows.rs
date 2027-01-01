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
	/// The callback the held seat hears the room through. It arrives and
	/// leaves with `seat`.
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub inbox: Option<FieldKey<custody::RoomInbox>>,
	/// The callback of a join under way. It becomes `inbox` when the room
	/// gives that join its seat, so a seat already held is heard until then.
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub entering: Option<FieldKey<custody::RoomInbox>>,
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
	/// Which room this is, as the room itself answered. A way into a room is
	/// matched to its row by this, never by a name two rooms can share, and it
	/// still answers when the row's own way in has been spent or revoked.
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub identity: Option<crate::room::membership::Identity>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub seat: Option<FieldKey<custody::RoomSeat>>,
	/// What the room lets the held seat do. It arrives and leaves with `seat`.
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub seat_kind: Option<MembershipKind>,
	/// Whether the held seat was taken under no name. It arrives and leaves
	/// with `seat`, while `reconnect` says how the next one is asked for.
	#[serde(default, skip_serializing_if = "core::ops::Not::not")]
	pub watching: bool,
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
	/// The name the reader goes by here: the one the directory assigned, or the
	/// one they asked for.
	pub fn nickname(&self) -> &Text<32> {
		self.assigned_nick.as_ref().unwrap_or(&self.nick)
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
			entering: None,
			access: Some(access),
			accepted: None,
			public_entry: None,
			publication: None,
			identity: None,
			seat: None,
			seat_kind: None,
			watching: false,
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

	/// The room ended the seat held here, or the one it had just granted, so
	/// nothing asks to be in it again until the person does.
	pub fn put_out(&mut self) {
		self.retire_connection();
		self.entering = None;
		self.reconnect = Reconnect::Manual;
	}
	/// Whether the room's word that it ended the membership heard through
	/// `inbox` still describes this row: it holds that membership, or it holds
	/// none and asks for none.
	pub fn put_out_of(&self, inbox: FieldKey<custody::RoomInbox>) -> bool {
		self.inbox == Some(inbox) || (self.seat.is_none() && self.reconnect == Reconnect::Manual)
	}
	/// Clear what a lost connection held: the seat, the subject and files it
	/// carried, the inbox, and the lines posted through it. The entrance,
	/// control, reconnect choice, and any join under way stay.
	pub fn retire_connection(&mut self) {
		self.retire_seat();
		self.lines = Default::default();
	}
	/// Ask to be in the room under the reader's name. A seat that watches it
	/// goes on watching until the room grants one.
	pub fn ask_in(&mut self) {
		let watches = matches!(self.reconnect, Reconnect::Watching | Reconnect::Joining);
		self.reconnect = if watches && self.seat.is_some() {
			Reconnect::Joining
		} else {
			Reconnect::Requested
		};
	}
	/// Clear the seat this session gave up and what came with it. The lines
	/// posted from it stay, because the server changes a line for whoever
	/// holds it, seated or not.
	pub fn retire_seat(&mut self) {
		if self.reconnect == Reconnect::Joining {
			self.reconnect = Reconnect::Watching;
		}
		self.seat = None;
		self.seat_kind = None;
		self.watching = false;
		self.subject = None;
		self.files = None;
		self.inbox = None;
	}
	pub fn entrance(&self) -> Option<custody::Coordinate> {
		entrance(self.access, self.accepted, self.public_entry.as_ref())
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
	/// The seat held on the room's roster and the inbox it is heard through. A
	/// row that watches holds a seat too, which is not one of these.
	pub fn on_roster(&self) -> Option<(FieldKey<custody::RoomInbox>, FieldKey<custody::RoomSeat>)> {
		self.inbox.zip(self.seat).filter(|_| !self.watching)
	}
	/// Whether the seat held here lets its holder post: the room allows it,
	/// and the seat has a name to post under.
	pub fn posts(&self) -> bool {
		self.seat.is_some() && self.seat_kind == Some(MembershipKind::Participant) && !self.watching
	}
	/// Take `way`, another way into the room this row already is, and ask to be
	/// in it. `held` is what the row's own way in still offers, or none when it
	/// no longer opens. The row keeps its own way in unless the other offers
	/// more, or offers as much and is a link. The newer link wins, because a
	/// seat outlives the revoking of the link that gave it.
	pub fn enter_through(&mut self, way: WayIn, held: Option<MembershipKind>) {
		self.ask_in();
		let WayIn { access, offers, link } = way;
		let takes = match held {
			None => true,
			Some(held) => (offers == held && link) || (offers == MembershipKind::Participant && offers != held),
		};
		if takes {
			self.access = Some(access);
			self.accepted = None;
			self.public_entry = None;
		}
	}
}

/// A way into a room, beside whatever row already stands for that room.
#[derive(Clone, Copy, Debug)]
pub struct WayIn {
	pub access: FieldKey<custody::RoomAccess>,
	/// The seat it offers.
	pub offers: MembershipKind,
	/// Whether it is a link, which opens until it is revoked. A room handed
	/// over live opens only while the connection it came on lasts.
	pub link: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PublicEntry {
	pub access: FieldKey<custody::DirectoryAccess>,
}

/// The one coordinate through which a room is entered: its link, its accepted
/// visit, or its public entry. A room with no entrance or several has none.
pub(in crate::content::session) fn entrance(
	access: Option<FieldKey<custody::RoomAccess>>,
	accepted: Option<FieldKey<custody::AcceptedAccess>>,
	public_entry: Option<&PublicEntry>,
) -> Option<custody::Coordinate> {
	match (access, accepted, public_entry) {
		(Some(key), None, None) => Some(custody::Coordinate::new(custody::Role::RoomAccess, key)),
		(None, Some(key), None) => Some(custody::Coordinate::new(custody::Role::AcceptedAccess, key)),
		(None, None, Some(entry)) => Some(custody::Coordinate::new(custody::Role::DirectoryAccess, entry.access)),
		_ => None,
	}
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
	fn a_row_keeps_the_better_way_in() {
		let mut posting = room(Some(key(2)), Some(key(3)));
		posting.seat_kind = Some(MembershipKind::Participant);
		let way = |offers, link| WayIn {
			access: key(5),
			offers,
			link,
		};
		let (reads, posts) = (MembershipKind::Observer, MembershipKind::Participant);
		posting.enter_through(way(posts, false), Some(posts));
		posting.enter_through(way(reads, true), Some(posts));
		assert_eq!(posting.access, Some(key(2)));
		posting.enter_through(way(posts, true), Some(posts));
		assert_eq!(posting.access, Some(key(5)), "a link outlasts an equal way in");
		let mut reading = room(Some(key(2)), Some(key(3)));
		reading.seat_kind = Some(MembershipKind::Observer);
		reading.reconnect = Reconnect::Watching;
		reading.enter_through(way(reads, false), Some(reads));
		assert_eq!(reading.access, Some(key(2)), "one more way to read gives nothing new");
		reading.enter_through(way(reads, false), None);
		assert_eq!(
			reading.access,
			Some(key(5)),
			"a way in that no longer opens is replaced"
		);
		reading.access = Some(key(2));
		reading.enter_through(way(posts, false), Some(reads));
		assert_eq!((reading.access, reading.reconnect), (Some(key(5)), Reconnect::Joining));
	}

	#[test]
	fn a_watcher_who_asks_in_watches_again_once_the_seat_is_lost() {
		let mut row = room(Some(key(2)), Some(key(3)));
		row.reconnect = Reconnect::Watching;
		row.ask_in();
		row.ask_in();
		assert_eq!(row.reconnect, Reconnect::Joining);
		let mut granted = row.clone();
		granted.reconnect = granted.reconnect.granted(false);
		granted.retire_connection();
		assert_eq!(
			granted.reconnect,
			Reconnect::Requested,
			"a granted join is asked for again"
		);
		row.retire_connection();
		assert_eq!(row.reconnect, Reconnect::Watching);
		row.ask_in();
		assert_eq!(row.reconnect, Reconnect::Requested, "no seat is left to watch from");
	}
}
