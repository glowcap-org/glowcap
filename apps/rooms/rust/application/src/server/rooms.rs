//! The rooms a server hosts: who is in each, what they say, the files they
//! post, the subject, and the invitations, links, and stewardship that let
//! others in. Connections are the adapter's keys (`C`) and capabilities its
//! tokens (`R`). The policy performs no effect. Every verb answers with the
//! notices to tell, the capabilities to give back, the directory events to
//! announce, and the history to persist, so the same decisions run under any
//! host and a test reads them without a wire.
//!
//! Actors are the adapter's to mint and the policy's to name: a verb that
//! answers a capability takes the adapter's freshly spawned token for it, so
//! a refusal hands the token straight back and never leaves an orphan.
//!
//! File events take the host's current monotonic milliseconds, from the same
//! origin as `advance`. Timer delivery reclaims quiet uploads. Event time also
//! checks expiry and dates each new or renewed reservation when no timer fired.
pub mod author_presence;
mod entrance;
mod files;
mod lines;
mod membership;
mod numbering;
pub use numbering::LineNumbers;
mod notice;
mod presence;
mod publications;
mod receipts;
mod seating;
mod state;
mod vacancy;
pub(crate) use state::roster_count;
#[cfg(test)]
mod tests;
pub mod wire;

pub use super::{Refusal, Release};
pub use entrance::{Bootstrap, Entrance, Fresh, Gate, Open, Opening};
pub use notice::{Blob, Effects, Mutation, Notice, Tell};
pub use publications::ThreadPublication;
pub use receipts::{Delivery, Differs};
pub use seating::Subscribed;
pub use state::{InvitationKey, LineKey, MembershipKey, RoomKey, UploadKey};
pub use vacancy::seat_held_ms;

/// The identity and display of a live room, without who is in it or activity.
pub struct RoomFace<'a> {
	pub key: &'a RoomKey,
	pub entry_id: &'a str,
	pub name: &'a str,
	pub durable_name: &'a str,
	pub listed: bool,
	/// How many people and bots are in it.
	pub members: usize,
}

/// One live room as an inventory reads it.
pub struct LiveRoom<'a, C> {
	pub key: &'a RoomKey,
	pub entry_id: &'a str,
	pub name: &'a str,
	/// The name durable authority files the room under.
	pub durable_name: &'a str,
	pub listed: bool,
	pub members: Vec<LiveMember<'a, C>>,
	/// Line capabilities this room generation still answers edits on.
	pub lines: usize,
	/// Uploads in flight into this room.
	pub uploads: usize,
}

pub struct LiveMember<'a, C> {
	pub membership: MembershipKey,
	/// None for a member who watches.
	pub nick: Option<&'a str>,
	pub connection: C,
	/// Why the member has stepped away. Empty while they are here.
	pub away: &'a str,
}

use super::history;
use crate::{
	directory::{RoomInfo, registration::Id},
	failure::FailureCode,
	files::{FileLimits, FileStore},
	room::policy::{MembershipKind, RoomPolicy},
};
use alloc::{collections::BTreeMap, string::String, vec::Vec};
use state::{Invitation, Line, Room, Upload};

pub const MAX_ROOM_MEMBERS: usize = 256;
/// Disconnected names retained for display in one live room generation.
pub const MAX_ROOM_OFFLINE: usize = crate::protocol_data::MAX_ROOM_OFFLINE;
/// Online and disconnected names in one room's roster. An explicit leave
/// removes a name. At this ceiling a disconnected row gives way to a live member,
/// and an online row is never evicted.
pub const MAX_ROSTER_SEEN: usize = MAX_ROOM_MEMBERS + MAX_ROOM_OFFLINE;
pub const MAX_ROOMS_PER_CREATOR: usize = 256;
pub const MAX_ROOM_INVITATIONS: usize = 64;
pub use crate::room::membership::MAX_AWAY;
pub const MAX_ROOM: usize = super::document::MAX_ROOM;

/// Why no room takes `name`, or `None` when one may. A room's name is shown
/// unescaped in every reader's display, and the server document refuses the
/// same characters in every name it keeps.
pub fn room_name_refusal(name: &str) -> Option<Refusal> {
	if name.is_empty() {
		return Some(Refusal::plain("a room name may not be empty"));
	}
	if name.encode_utf16().count() > MAX_ROOM {
		return Some(Refusal::coded(
			FailureCode::RoomTooLong,
			alloc::format!("a room name may be at most {MAX_ROOM} characters"),
		));
	}
	crate::text::carries_control_or_direction(name).then(|| Refusal::plain(super::document::NAME_CHARACTERS))
}
/// The lines a room membership's `history` answers.
pub const HISTORY_ANSWERED: usize = 100;

/// A refusal that carries back the tokens the adapter minted for the verb.
#[derive(Debug, PartialEq, Eq)]
pub struct Refused<R> {
	pub refusal: Refusal,
	/// The adapter's own tokens, given back in the order they were handed in.
	pub returned: Vec<R>,
}

/// Every live room on one server.
pub struct Rooms<C, R> {
	rooms: BTreeMap<RoomKey, Room<C, R>>,
	/// The rooms nobody is in, and what each waits for.
	vacant: vacancy::Vacancies<C>,
	/// Listed rooms by folded public name. A managed room listed under a
	/// public name stands here too, under its managed key.
	public: BTreeMap<String, RoomKey>,
	by_entry: BTreeMap<String, RoomKey>,
	per_owner: BTreeMap<C, usize>,
	/// Every line a room still answers edits on. Each room's own set names
	/// its share, oldest first.
	lines: BTreeMap<LineKey, Line>,
	/// The line behind each history row this process made, so a row leaving
	/// the index retires its line in one lookup.
	kept_lines: BTreeMap<history::Token, LineKey>,
	/// The line each named post made, by its author and then its operation
	/// name, while that line stands in `lines`. A post repeated under a name
	/// is answered from here and makes no second line.
	named: BTreeMap<crate::room::author::Author, BTreeMap<alloc::boxed::Box<str>, LineKey>>,
	uploads: BTreeMap<UploadKey, Upload<C>>,
	invitations: BTreeMap<InvitationKey, Invitation<C>>,
	files: FileStore,
	history: Option<history::Index>,
	numbering: LineNumbers,
	pending_history_delete: Option<RoomKey>,
	next: u64,
}

impl<C: Copy + Ord, R: Clone> Rooms<C, R> {
	/// `history` is the retention policy the operator stated. `None` keeps
	/// nothing, and `history` on a membership is then not a method.
	pub fn new(history: Option<history::Index>, limits: FileLimits) -> Self {
		Self::numbered(history, limits, LineNumbers::default())
	}

	/// Open with the line numbers reserved before this server run.
	pub fn numbered(history: Option<history::Index>, limits: FileLimits, numbering: LineNumbers) -> Self {
		Self {
			rooms: BTreeMap::new(),
			vacant: Default::default(),
			public: BTreeMap::new(),
			by_entry: BTreeMap::new(),
			per_owner: BTreeMap::new(),
			lines: BTreeMap::new(),
			kept_lines: BTreeMap::new(),
			named: BTreeMap::new(),
			uploads: BTreeMap::new(),
			invitations: BTreeMap::new(),
			files: FileStore::new(limits),
			history,
			numbering,
			pending_history_delete: None,
			next: 0,
		}
	}
	/// Follow a new durable authority. Marks for publications it can no longer
	/// reopen are pruned, each live room learns what the authority holds of it,
	/// and the empty rooms that wait are matched to it.
	pub fn follow_authority(&mut self, authority: &super::links::Authority, now: u64) {
		self.numbering.retain_publications(authority);
		for room in self.rooms.values_mut() {
			room.retain_numbering = numbering::publication(&room.key, authority);
			room.owned = authority.owned_name(room.key.durable_name()).is_some();
		}
		self.hold_empty(authority, now);
	}

	/// Admit nobody under this room key until the room's history is erased.
	pub fn hold_history_delete(&mut self, room: RoomKey) {
		self.pending_history_delete = Some(room);
	}

	pub fn release_history_delete(&mut self) {
		self.pending_history_delete = None;
	}

	fn not_being_forgotten(&self, room: &RoomKey) -> Result<(), Refusal> {
		if self.pending_history_delete.as_ref() == Some(room) {
			return Err(Refusal::coded(
				FailureCode::AdmissionBusy,
				"the server is removing this room's kept lines",
			));
		}
		Ok(())
	}

	pub fn keeps_history(&self) -> bool {
		self.history.is_some()
	}
	pub fn files(&self) -> &FileStore {
		&self.files
	}
	fn next_id(&mut self) -> u64 {
		self.next += 1;
		self.next
	}
	/// The live rooms a directory lists: listed, occupied, with what its
	/// public name offers.
	pub fn listed(&self) -> impl Iterator<Item = RoomInfo> + '_ {
		self.listed_after(None).map(|(_, room)| room)
	}
	/// The listed rooms in key order, each with the key it is held under,
	/// starting after `after` when a page cursor names one.
	pub fn listed_after(&self, after: Option<&str>) -> impl Iterator<Item = (&str, RoomInfo)> + '_ {
		let from = match after {
			Some(key) => core::ops::Bound::Excluded(RoomKey::from_text(key)),
			None => core::ops::Bound::Unbounded,
		};
		self.rooms
			.range((from, core::ops::Bound::Unbounded))
			.filter(|(_, room)| room.policy.is_listed() && !room.members.is_empty())
			.map(|(key, room)| (key.as_str(), room.info()))
	}
	/// Each identity without building the full live inventory.
	pub fn faces(&self) -> impl Iterator<Item = RoomFace<'_>> + '_ {
		self.rooms.values().map(Room::face)
	}
	/// Look up a live room by its exact key for an operation that owns that identity.
	pub fn face_by_key(&self, key: &RoomKey) -> Option<RoomFace<'_>> {
		self.rooms.get(key).map(Room::face)
	}
	/// Every live room, listed or not, for the inventories an operator reads.
	pub fn live(&self) -> impl Iterator<Item = LiveRoom<'_, C>> + '_ {
		self.rooms.values().map(|room| LiveRoom {
			key: &room.key,
			entry_id: room.entry_id.as_str(),
			name: &room.name,
			durable_name: room.durable_name(),
			listed: room.policy.is_listed(),
			members: room
				.members
				.iter()
				.map(|member| LiveMember {
					membership: member.key,
					nick: member.nick.as_deref(),
					connection: member.connection,
					away: &member.away,
				})
				.collect(),
			lines: room.lines.len(),
			uploads: self.uploads.values().filter(|upload| upload.room == room.key).count(),
		})
	}
	/// Any live room by the exact id of its generation, listed or not.
	pub fn room_by_entry(&self, entry_id: &str) -> Option<&RoomKey> {
		self.rooms
			.values()
			.find(|room| room.entry_id.as_str() == entry_id)
			.map(|room| &room.key)
	}
	/// An operator ends one exact membership: the member hears why, and the
	/// leave follows.
	pub fn end_membership(&mut self, key: &RoomKey, membership: MembershipKey, why: &str, now: u64) -> Effects<C, R> {
		let mut effects = Effects::default();
		let Some((connection, inbox)) = self
			.rooms
			.get(key)
			.and_then(|room| room.member(membership))
			.map(|member| (member.connection, member.inbox.clone()))
		else {
			return effects;
		};
		effects.tell(connection, inbox, Notice::Ended(why.into()));
		self.hold_seat(key, membership, now);
		effects.extend(self.leave_member(key, membership, None, seating::Departure::Ended));
		effects
	}
	/// An operator removes one exact room generation: every member hears
	/// why, the room goes, and a listed one is announced closed. It waits for
	/// them as it does for a dropped connection.
	pub fn retire_room(&mut self, key: &RoomKey, why: &str, now: u64) -> Effects<C, R> {
		let mut effects = Effects::default();
		let Some(room) = self.rooms.get(key) else {
			return effects;
		};
		let listed = room.policy.is_listed();
		let entry = room.info();
		for member in &room.members {
			effects.tell(member.connection, member.inbox.clone(), Notice::Ended(why.into()));
		}
		self.hold_seats(key, now);
		effects.extend(self.forget_room(key));
		if listed {
			effects.events.push(crate::directory::Event::Room {
				kind: crate::directory::RoomChange::Closed,
				entry,
			});
		}
		effects
	}
	/// Delete a room whose name is being freed: anyone in it hears why, and
	/// its kept lines go, so the next room under that name starts empty. The
	/// key is what history files the room under, whether or not it is live.
	pub fn erase_room(&mut self, key: &RoomKey, why: &str, now: u64) -> Effects<C, R> {
		let effects = self.retire_room(key, why, now);
		self.stop_waiting(key);
		self.numbering.room_live(key);
		if let Some(history) = &mut self.history {
			history.forget_room(key.as_str());
		}
		effects
	}
	/// Whether history keeps anything under `key`, live room or not. A factory
	/// reset leaves kept lines that no authority row names, and Forget reaches
	/// them through this.
	pub fn holds_history(&self, key: &RoomKey) -> bool {
		self.history.as_ref().is_some_and(|history| history.holds(key.as_str()))
	}
	pub fn room_name(&self, key: &RoomKey) -> Option<&str> {
		self.rooms.get(key).map(|room| room.name.as_str())
	}
	pub fn member_count(&self, key: &RoomKey) -> usize {
		self.rooms.get(key).map_or(0, |room| room.members.len())
	}
	/// The nick `connection` is in `key` under.
	pub fn nick_of(&self, key: &RoomKey, connection: C) -> Option<&str> {
		self.rooms
			.get(key)
			.and_then(|room| room.member_of(connection))
			.and_then(|member| member.nick.as_deref())
	}
	/// The live listed room under a public name.
	pub fn public_key_of(&self, name: &str) -> Option<RoomKey> {
		self.public.get(&state::folded(name)).cloned()
	}
	/// The live listed room a public name belongs to, entered or not. `open`
	/// refuses the name from the moment the room opens, so a lookup by name
	/// answers for it from then on. Occupancy belongs to the listing.
	pub fn named(&self, name: &str) -> Option<RoomInfo> {
		self.public.get(&state::folded(name)).map(|key| self.rooms[key].info())
	}
	/// Whether a public name is taken by a live listed room.
	pub fn public_name_taken(&self, name: &str) -> bool {
		self.public.contains_key(&state::folded(name))
	}
	/// Whether listing a room as `name` meets another room this server answers
	/// for: a live listed room, an empty one whose members may still return,
	/// a managed room's recorded name, or a durable room link. `own` is the
	/// room asking, which meets neither its own record nor its own wait. A
	/// managed room may also meet itself live.
	pub fn listed_name_taken(&self, name: &str, own: Option<&RoomKey>, authority: &super::links::Authority) -> bool {
		let public = RoomKey::public(name);
		let live = self
			.public
			.get(&state::folded(name))
			.is_some_and(|key| key.is_public() || Some(key) != own);
		let waiting = Some(&public) != own && self.vacant.until(&public).is_some();
		live || waiting || authority.public_name_taken(name, own.map(RoomKey::durable_name))
	}
	/// A fresh registration id for a public-room generation, drawn by the
	/// adapter. The policy checks it names nothing live.
	pub fn entry_id_known(&self, id: &Id) -> bool {
		self.by_entry.contains_key(id.as_str())
	}
	/// The exact live incarnation used for reconnect admission. A room name
	/// may be reused. Accounting must not mistake it for this generation.
	pub fn generation(&self, key: &RoomKey) -> Option<&str> {
		self.rooms.get(key).map(|room| room.entry_id.as_str())
	}
	pub(super) fn public_kind(policy: RoomPolicy) -> MembershipKind {
		policy.public_membership().unwrap_or(MembershipKind::Observer)
	}
}
