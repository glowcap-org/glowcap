//! How the inventories name a room's authority: the face a durable link
//! shows, and the stewardship row a room answers. Both are built from the
//! live rooms and the durable authority together, the two places that must
//! agree, and both the diagnostic snapshot and the operator read them here
//! so one page cannot call a room `design` while the other calls it by its
//! durable key.
use crate::{
	directory::creation::RecoveryKey,
	room::authority::Kind,
	server::{
		links::Authority,
		rooms::{RoomFace, RoomKey, Rooms},
	},
};
use alloc::{
	collections::BTreeMap,
	string::{String, ToString},
	vec::Vec,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Visibility {
	Listed,
	Private,
}
impl Visibility {
	pub const fn name(self) -> &'static str {
		match self {
			Self::Listed => "listed",
			Self::Private => "private",
		}
	}
}

/// What a durable link is called and whether it is listed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LinkFace {
	pub name: String,
	pub label: String,
	pub visibility: Visibility,
}

pub fn link_face<C: Copy + Ord, R: Clone>(rooms: &Rooms<C, R>, authority: &Authority, name: &str) -> LinkFace {
	let live = live_room(rooms, name);
	let managed = authority.managed_room(name);
	let private = match (&live, managed) {
		(Some(live), _) => !live.listed,
		(None, Some(managed)) => !managed.policy.is_listed(),
		(None, None) => RecoveryKey::accepts(name),
	};
	LinkFace {
		name: name.into(),
		label: live
			.map(|live| live.name.to_string())
			.or_else(|| managed.map(|managed| managed.name.clone()))
			.unwrap_or_else(|| if private { String::new() } else { name.into() }),
		visibility: if private {
			Visibility::Private
		} else {
			Visibility::Listed
		},
	}
}

/// One room this server owns with its issued moderator and manager links.
/// `name` is the durable name the operator verbs accept: a private room's
/// opaque key, never its label.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StewardshipRow {
	pub name: String,
	pub label: String,
	pub visibility: Visibility,
	/// Which room this is, and as of when. It changes when a link of the room
	/// is issued or revoked, when the room is opened anew, and when it is
	/// forgotten and another takes its name.
	pub version: String,
	/// The current moderator sturdyref, present exactly while one is issued.
	pub steward: Option<String>,
	/// The current manager sturdyref, present exactly while one is issued.
	pub manager: Option<String>,
	/// An IRC bridge runs this room. It takes no manager link and cannot be
	/// forgotten here.
	pub bridged: bool,
	/// How many people and bots are in the room now.
	pub members: u64,
	/// How long an empty private room has left before it is deleted, in
	/// milliseconds, while it waits for its people to come back.
	pub expires_in: Option<u64>,
}

/// Every room with something to steward, sorted by what a reader sees each
/// room called. They are every live room, every room
/// a link stands for (a published room link, an issued moderator link, an
/// issued manager link, a revoked room link that keeps its place in the
/// bounded registry), and every managed room record, which holds a public
/// name and a policy until the operator forgets it. `link` answers the
/// sturdyref of an issued moderator or manager link. A revoked moderator
/// or manager link keeps only a generation counter. The counter is no room
/// and takes no place, so it has no row.
pub fn stewardship_rows<C: Copy + Ord, R: Clone>(
	rooms: &Rooms<C, R>,
	authority: &Authority,
	link: impl Fn(Kind, &str) -> Option<String>,
	now: u64,
) -> Vec<StewardshipRow> {
	let mut rows: Vec<_> = stewardship_candidates(rooms, authority, link, now).collect();
	rows.sort_by_cached_key(|row| stewardship_order(&row.name, &row.label));
	rows
}

/// Visit the same durable names without building or sorting an inventory of rows.
pub fn stewardship_candidates<'a, C: Copy + Ord + 'a, R: Clone + 'a>(
	rooms: &'a Rooms<C, R>,
	authority: &'a Authority,
	link: impl Fn(Kind, &str) -> Option<String> + 'a,
	now: u64,
) -> impl Iterator<Item = StewardshipRow> + 'a {
	let mut names: BTreeMap<_, _> = rooms
		.faces()
		.map(|room| (room.durable_name.to_lowercase(), (room.durable_name, Some(room))))
		.collect();
	for name in authority.owned_names() {
		names.entry(name.to_lowercase()).or_insert((name, None));
	}
	names
		.into_values()
		.map(move |(name, live)| row_of(live.as_ref(), authority, &link, name, rooms.expires_in(name, now)))
}

/// The durable name the operator's verbs act on: a live room's, or one the
/// authority holds something under, matched the way links fold names. The
/// list reads the same set, so every row it shows can be acted on.
///
/// A room is never found by its label. A room with its own key can be labeled
/// with the name another room is filed under, and a row's act is for its own
/// room.
pub fn owned_name<C: Copy + Ord, R: Clone>(rooms: &Rooms<C, R>, authority: &Authority, asked: &str) -> Option<String> {
	live_room(rooms, asked)
		.map(|room| String::from(room.durable_name))
		.or_else(|| authority.owned_name(asked).map(String::from))
}

/// The live room filed under `name`. One room's public name can read as the
/// text of another's key, and the keyed room comes first.
fn live_room<'a, C: Copy + Ord, R: Clone>(rooms: &'a Rooms<C, R>, name: &str) -> Option<RoomFace<'a>> {
	RecoveryKey::accepts(name)
		.then(|| rooms.face_by_key(&RoomKey::managed(name)))
		.flatten()
		.or_else(|| rooms.face_by_key(&RoomKey::public(name)))
}

/// The row `name` answers right now, whether or not the list holds it: the
/// reply to issuing or revoking a link reads it after the change, when the
/// last link of a room nobody is in has just gone.
pub fn stewardship_row<C: Copy + Ord, R: Clone>(
	rooms: &Rooms<C, R>,
	authority: &Authority,
	link: impl Fn(Kind, &str) -> Option<String>,
	name: &str,
	now: u64,
) -> StewardshipRow {
	row_of(
		live_room(rooms, name).as_ref(),
		authority,
		&link,
		name,
		rooms.expires_in(name, now),
	)
}

/// The version of the room link `name` has now. One made after it is revoked
/// is another.
pub fn link_version(authority: &Authority, name: &str) -> String {
	authority.room_link_generation(name).to_string()
}

/// The version of the room `name` names right now.
pub fn room_version<C: Copy + Ord, R: Clone>(rooms: &Rooms<C, R>, authority: &Authority, name: &str) -> String {
	version_of(live_room(rooms, name).as_ref(), authority, name)
}

fn version_of(live: Option<&RoomFace<'_>>, authority: &Authority, name: &str) -> String {
	alloc::format!(
		"{}.{}.{}.{}.{}",
		live.map_or("", |room| room.entry_id),
		authority.room_link_generation(name),
		authority.steward_generation(name),
		authority.manager_generation(name),
		authority.managed_room(name).map_or(0, |managed| managed.generation),
	)
}

fn row_of(
	live: Option<&RoomFace<'_>>,
	authority: &Authority,
	link: &impl Fn(Kind, &str) -> Option<String>,
	name: &str,
	expires_in: Option<u64>,
) -> StewardshipRow {
	let managed = authority.managed_room(name);
	let (label, visibility) = match (live, managed) {
		(Some(room), _) => (
			room.name.to_string(),
			if room.listed {
				Visibility::Listed
			} else {
				Visibility::Private
			},
		),
		(None, Some(managed)) => (
			managed.name.clone(),
			if managed.policy.is_listed() {
				Visibility::Listed
			} else {
				Visibility::Private
			},
		),
		(None, None) if RecoveryKey::accepts(name) => (String::new(), Visibility::Private),
		(None, None) => (name.into(), Visibility::Listed),
	};
	StewardshipRow {
		name: name.into(),
		label,
		visibility,
		version: version_of(live, authority, name),
		steward: if authority.has_steward(name) {
			link(Kind::Steward, name)
		} else {
			None
		},
		manager: if authority.has_manager(name) {
			link(Kind::Manager, name)
		} else {
			None
		},
		bridged: false,
		members: live.map_or(0, |room| room.members as u64),
		expires_in,
	}
}

/// What a reader sees a row called.
pub fn shown(row: &StewardshipRow) -> &str {
	shown_name(&row.name, &row.label)
}

/// Shared ordering for Rooms and bridged stewardship rows. Compute each
/// Unicode-folded key once, rather than allocating during every comparison.
pub fn stewardship_order(name: &str, label: &str) -> (String, String) {
	(shown_name(name, label).to_lowercase(), name.into())
}

fn shown_name<'a>(name: &'a str, label: &'a str) -> &'a str {
	if label.is_empty() { name } else { label }
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::server::document::Document;

	/// A kept document where room "old" has an issued manager and nothing
	/// else, and a managed room has a manager whose issue was withdrawn.
	const KEPT: &str = r#"{"version":1,"identitySeed":"0101010101010101010101010101010101010101010101010101010101010101","roomLinkSecret":"0202020202020202020202020202020202020202020202020202020202020202","linkedRooms":["Garden","~00000000000000000000000000000001"],"revokedRooms":["old"],"roomLinkGenerations":[{"name":"garden","generation":3}],"stewards":[{"name":"garden","generation":1,"issued":true}],"managers":[{"name":"~00000000000000000000000000000001","generation":2,"issued":false},{"name":"old","generation":1,"issued":true}],"managedRooms":[{"id":"~00000000000000000000000000000001","name":"Garden","generation":2,"policy":{"visibility":"listed","entry":"open","speaking":"moderated"}}],"subjects":[{"name":"garden","description":"seedlings","link":"ocapn://peer.tcp/s/c3dpc3M"},{"name":"~00000000000000000000000000000001","description":"kept"}]}"#;

	/// A document after "Garden"'s link was taken down and both manager
	/// links were revoked: "garden" is a manager tombstone with no room, and
	/// the managed record stands with nothing issued.
	const TOMBSTONES: &str = r#"{"version":1,"identitySeed":"0101010101010101010101010101010101010101010101010101010101010101","roomLinkSecret":"0202020202020202020202020202020202020202020202020202020202020202","linkedRooms":[],"revokedRooms":["Garden","~00000000000000000000000000000001"],"roomLinkGenerations":[{"name":"garden","generation":3}],"stewards":[],"managers":[{"name":"garden","generation":2,"issued":false},{"name":"~00000000000000000000000000000001","generation":2,"issued":false}],"managedRooms":[{"id":"~00000000000000000000000000000001","name":"Garden","generation":2,"policy":{"visibility":"listed","entry":"open","speaking":"moderated"}}],"subjects":[]}"#;

	#[test]
	fn a_tombstone_has_no_row_and_a_managed_record_keeps_one() {
		let authority = Authority::read(&Document::decode(TOMBSTONES).unwrap()).unwrap();
		let rooms = Rooms::<u8, u8>::new(None, crate::files::FileLimits::default());
		let link = |_: Kind, _: &str| Some(String::from("ocapn://held"));
		let rows = stewardship_rows(&rooms, &authority, link, 0);
		assert_eq!(
			rows.iter().map(|row| row.name.as_str()).collect::<Vec<_>>(),
			["Garden", "~00000000000000000000000000000001"],
			"a revoked room link holds a place, and so does a managed record"
		);
		assert_eq!(owned_name(&rooms, &authority, "garden").as_deref(), Some("Garden"));
		let managed = &rows[1];
		assert_eq!(
			(managed.label.as_str(), managed.visibility),
			("Garden", Visibility::Listed)
		);
		assert_eq!((&managed.steward, &managed.manager), (&None, &None));
		let answered = stewardship_row(&rooms, &authority, link, "garden", 0);
		assert_eq!(
			(answered.label.as_str(), answered.visibility),
			("garden", Visibility::Listed)
		);
		assert_eq!((answered.steward, answered.manager), (None, None));
		let forgotten = authority
			.with_room_forgotten("~00000000000000000000000000000001")
			.unwrap()
			.expect("a record to drop");
		assert_eq!(
			stewardship_rows(&rooms, &forgotten, link, 0)
				.iter()
				.map(|row| row.name.as_str())
				.collect::<Vec<_>>(),
			["Garden"]
		);
		let again = forgotten
			.remembered("~00000000000000000000000000000001", false, true, None)
			.unwrap()
			.expect("a manager to issue");
		assert!(
			again.manager_generation("~00000000000000000000000000000001") > 2,
			"a forgotten room's manager link is never minted again"
		);
		let cleared = forgotten
			.with_room_forgotten("garden")
			.unwrap()
			.expect("counters to drop");
		assert!(cleared.document().revoked_rooms.as_slice().is_empty());
		assert!(stewardship_rows(&rooms, &cleared, link, 0).is_empty());
	}

	#[test]
	fn every_listed_name_is_owned_and_a_stranger_is_not() {
		let authority = Authority::read(&Document::decode(KEPT).unwrap()).unwrap();
		let rooms = Rooms::<u8, u8>::new(None, crate::files::FileLimits::default());
		let rows = stewardship_rows(&rooms, &authority, |_, _| None, 0);
		assert_eq!(rows.len(), 3, "a linked room, a managed record, a manager-only room");
		for row in &rows {
			assert_eq!(
				owned_name(&rooms, &authority, &row.name.to_uppercase()).as_deref(),
				Some(row.name.as_str()),
				"{} resolves however it is cased",
				row.name
			);
		}
		assert_eq!(owned_name(&rooms, &authority, "nowhere"), None);
	}

	/// A public room nobody is in keeps its subject, which is one of a bounded
	/// number. Its row is how an operator forgets it.
	#[test]
	fn a_subject_with_no_room_or_link_has_a_row_and_is_forgotten_through_it() {
		let kept = Authority::read(&Document::decode(KEPT).unwrap()).unwrap();
		let subject = crate::room::subject::Subject::new("left behind".into(), None).unwrap();
		let authority = kept.with_subject("Empty", &subject).unwrap().unwrap();
		let rooms = Rooms::<u8, u8>::new(None, crate::files::FileLimits::default());
		let rows = stewardship_rows(&rooms, &authority, |_, _| None, 0);
		assert_eq!(rows.len(), 4);
		assert_eq!(owned_name(&rooms, &authority, "EMPTY").as_deref(), Some("Empty"));
		let forgotten = authority.with_room_forgotten("Empty").unwrap().unwrap();
		assert_eq!(forgotten.subject("Empty"), None);
		assert_eq!(stewardship_rows(&rooms, &forgotten, |_, _| None, 0).len(), 3);
		assert_eq!(owned_name(&rooms, &forgotten, "Empty"), None);
	}

	#[test]
	fn a_manager_with_no_members_link_or_steward_still_has_a_row() {
		let authority = Authority::read(&Document::decode(KEPT).unwrap()).unwrap();
		let rooms = Rooms::<u8, u8>::new(None, crate::files::FileLimits::default());
		let link = |kind, _: &str| {
			Some(match kind {
				Kind::Manager => "ocapn://held/m".into(),
				_ => "ocapn://held/s".into(),
			})
		};
		let rows = stewardship_rows(&rooms, &authority, link, 0);
		let old = rows
			.iter()
			.find(|row| row.name == "old")
			.expect("the manager's room is listed");
		assert_eq!(old.manager.as_deref(), Some("ocapn://held/m"));
		assert_eq!(old.steward, None);
		let managed = rows
			.iter()
			.find(|row| row.name == "~00000000000000000000000000000001")
			.expect("the managed room is listed");
		assert_eq!(
			managed.manager, None,
			"a revoked manager is not held, the room link lists the room"
		);
		let garden = rows
			.iter()
			.find(|row| row.name.eq_ignore_ascii_case("garden"))
			.expect("the steward's room is listed");
		assert_eq!(garden.steward.as_deref(), Some("ocapn://held/s"));
		assert_eq!(
			garden.manager, None,
			"a room with no manager generation asks for no link"
		);
	}
}
