//! The seven inventories as sources a page is cut from, each row beside the
//! exact act that retires it. Every row is drawn from the live policies and
//! the durable authority, so what the operator reads is what the server
//! holds, and every act names its target by an id that cannot drift onto a
//! replacement.
pub mod irc;
use super::{
	super::{
		faces::{StewardshipRow, link_face, link_version, stewardship_candidates, stewardship_order},
		journal::Journal,
	},
	Category, MAX_MEMBERS_PER_ROOM, ReferenceKind,
	page::{Key, Source, ordinal, search_text},
	rows::{RoomKind, Row},
};
use crate::{
	room::authority::Kind,
	server::{
		directory::Directory,
		links::Authority,
		rooms::{MembershipKey, RoomKey, Rooms},
	},
};
use alloc::{
	collections::BTreeMap,
	format,
	string::{String, ToString},
	vec::Vec,
};

/// The place of a room's row: by the name it is shown under, which is its
/// label when it has one. `source` keeps a bridged publication apart from a
/// room of the same name.
fn shown_key(name: &str, label: &str, source: &str) -> Key {
	let (order, name) = stewardship_order(name, label);
	Key::new(&order, &format!("{source}{name}"))
}

/// The place of a row its list sorts by one name.
fn named(name: &str) -> Key {
	Key::new(&name.to_lowercase(), name)
}

/// A journal row's place: newest first.
fn trouble_key(seq: u64) -> Key {
	Key::new(&ordinal(u64::MAX - seq), "")
}

/// A room's place: this directory's rooms, then the peered, then the
/// bridged, each by name.
fn room_key(group: char, name: &str, id: &str) -> Key {
	Key::new(&format!("{group}{}", name.to_lowercase()), id)
}

/// A reference's place: kinds in the order that puts children before their
/// owners, and one kind by room and then member. The break between the two
/// sorts before any letter, so one room's rows stay together.
fn reference_key(kind: ReferenceKind, room: &str, member: &str, id: &str) -> Key {
	let rank = match kind {
		ReferenceKind::Membership => '0',
		ReferenceKind::ForeignRoom => '1',
		ReferenceKind::PendingPeering => '2',
		ReferenceKind::SignalExchange => '3',
		ReferenceKind::OfferedInbox => '4',
		ReferenceKind::Signaling => '5',
		ReferenceKind::Registration => '6',
	};
	Key::new(&format!("{rank}{}\0{}", room.to_lowercase(), member.to_lowercase()), id)
}

fn stewardship_search_text(row: &StewardshipRow) -> String {
	search_text(&[&row.name, &row.label, row.visibility.name()])
}

/// One accepted session as the inventories name it.
pub struct SessionRow<C> {
	/// When the session was accepted among the others, which is the order
	/// the list keeps.
	pub arrival: u64,
	pub id: String,
	pub transport: String,
	pub nick: String,
	pub connection: C,
}

/// One room another directory published here, live or still resolving.
pub struct ForeignFace {
	pub id: String,
	pub name: String,
	pub origin: String,
	pub proof: &'static str,
	pub live: bool,
}

/// Everything the inventories read.
pub struct View<'a, C, R> {
	pub rooms: &'a Rooms<C, R>,
	/// The clock the rooms' waits are read against.
	pub now: u64,
	pub directory: &'a Directory<C, R>,
	pub authority: &'a Authority,
	pub sessions: Vec<SessionRow<C>>,
	/// The caller's own connection, marked `you` where it appears.
	pub caller: C,
	pub journal: &'a Journal,
	pub foreign: Vec<ForeignFace>,
	pub irc: Vec<irc::Face<C>>,
}

/// The exact act a row's retire performs.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Act {
	RevokeIrcSteward {
		publication: String,
		token: String,
	},
	RemoveIrc(String),
	EndIrcMembership {
		publication: String,
		membership: u64,
	},
	RevokeRoomLink(String),
	RevokeRegistration(String),
	/// By the session's operator id. The caller's own connection stays.
	Disconnect(String),
	/// By the room generation's exact entry id.
	RemoveRoom(String),
	/// By the publication's exact id, live or still resolving.
	RemoveForeign(String),
	EndMembership {
		room: RoomKey,
		membership: MembershipKey,
	},
	ReleaseOffered {
		nick: String,
		peer: String,
	},
	ReleaseSignaling(String),
	DropExchange(String),
}

impl<C: Copy + Ord, R: Clone> View<'_, C, R> {
	fn session_id(&self, connection: C) -> Option<&str> {
		self.sessions
			.iter()
			.find(|session| session.connection == connection)
			.map(|session| session.id.as_str())
	}
	/// The sources of one category, each with its place in the list.
	pub fn sources(&self, category: Category, link: &dyn Fn(Kind, &str) -> Option<String>) -> Vec<Source<Row, Act>> {
		let mut sources: Vec<_> = match category {
			Category::Stewardships => stewardship_candidates(self.rooms, self.authority, link, self.now)
				.map(|row| Source {
					key: shown_key(&row.name, &row.label, "0"),
					text: stewardship_search_text(&row),
					retire: None,
					row: Row::Stewardship(row),
				})
				.collect(),
			Category::Links => self
				.authority
				.linked_rooms()
				.map(|name| {
					let face = link_face(self.rooms, self.authority, name);
					Source {
						key: shown_key(&face.name, &face.label, ""),
						text: search_text(&[&face.name, &face.label, face.visibility.name()]),
						retire: Some(Act::RevokeRoomLink(face.name.clone())),
						row: Row::Link {
							name: face.name,
							label: face.label,
							visibility: face.visibility,
							version: link_version(self.authority, name),
						},
					}
				})
				.collect(),
			Category::Registrations => self
				.directory
				.registrations()
				.filter_map(|registration| {
					let session = self.session_id(registration.connection)?.to_string();
					Some(Source {
						key: named(&registration.nick),
						text: search_text(&[&registration.nick, &session]),
						// The caller's own name is what lets the directory still
						// address the connection answering this ask, so no row removes it.
						retire: (registration.connection != self.caller)
							.then(|| Act::RevokeRegistration(registration.nick.clone())),
						row: Row::Registration {
							nick: registration.nick,
							session,
							you: registration.connection == self.caller,
						},
					})
				})
				.collect(),
			Category::Sessions => self
				.sessions
				.iter()
				.map(|session| Source {
					key: Key::new(&ordinal(session.arrival), &session.id),
					text: search_text(&[&session.id, &session.transport, &session.nick]),
					// The caller's own connection stays: it is answering this ask.
					retire: (session.connection != self.caller).then(|| Act::Disconnect(session.id.clone())),
					row: Row::Session {
						id: session.id.clone(),
						transport: session.transport.clone(),
						nick: session.nick.clone(),
						you: session.connection == self.caller,
					},
				})
				.collect(),
			Category::Rooms => self
				.rooms
				.live()
				.map(|room| {
					let members: Vec<(String, String, String)> = room
						.members
						.iter()
						.take(MAX_MEMBERS_PER_ROOM)
						.map(|member| {
							(
								member.nick.unwrap_or_default().to_string(),
								self.session_id(member.connection).unwrap_or("").to_string(),
								member.away.to_string(),
							)
						})
						.collect();
					let nicks: Vec<&str> = members.iter().map(|(nick, _, _)| nick.as_str()).collect();
					let mut parts = alloc::vec![room.entry_id, room.name, "local"];
					parts.extend(nicks);
					Source {
						key: room_key('0', room.name, room.entry_id),
						text: search_text(&parts),
						retire: Some(Act::RemoveRoom(room.entry_id.to_string())),
						row: Row::Room {
							id: room.entry_id.to_string(),
							kind: if room.listed {
								RoomKind::Local
							} else {
								RoomKind::Private
							},
							name: room.name.to_string(),
							origin: String::new(),
							proof: "local",
							// One owned inbox occurrence per member. Published
							// controls live in the Host and consult generation
							// keys; this room retains none of their Ref handles.
							retained: Some(room.members.len() as u64),
							members_more: room.members.len() > MAX_MEMBERS_PER_ROOM,
							members,
						},
					}
				})
				.chain(self.foreign.iter().map(|foreign| Source {
					key: room_key('1', &foreign.name, &foreign.id),
					text: search_text(&[&foreign.id, &foreign.name, &foreign.origin, foreign.proof]),
					retire: Some(Act::RemoveForeign(foreign.id.clone())),
					row: Row::Room {
						id: foreign.id.clone(),
						kind: if foreign.live {
							RoomKind::Peered
						} else {
							RoomKind::PendingPeered
						},
						name: foreign.name.clone(),
						origin: foreign.origin.clone(),
						proof: foreign.proof,
						// The one capability held: the room its source handed.
						retained: Some(1),
						members: Vec::new(),
						members_more: false,
					},
				}))
				.collect(),
			Category::References => return self.references(|_| true),
			Category::Trouble => self
				.journal
				.rows()
				.map(|entry| Source {
					key: trouble_key(entry.seq),
					text: search_text(&[&entry.source, &entry.reason]),
					retire: None,
					row: Row::Trouble {
						source: entry.source.clone(),
						reason: entry.reason.clone(),
						count: entry.count,
					},
				})
				.collect(),
		};
		sources.extend(self.irc_sources(category));
		sources
	}
	/// The retained references, children before their owners, so one act
	/// removes exactly the row it names rather than cascading. A page keeps
	/// that order between kinds, and sorts one kind by room and member.
	/// Test the id before building the row, search text or action. A release
	/// needs only the chosen references, even in a large directory.
	pub fn references(&self, selected: impl Fn(&str) -> bool) -> Vec<Source<Row, Act>> {
		let mut out = Vec::new();
		let mut push = |kind: ReferenceKind,
		                id: String,
		                owner: &'static str,
		                room: String,
		                member: String,
		                detail: String,
		                act: Option<Act>| {
			out.push(Source {
				key: reference_key(kind, &room, &member, &id),
				text: search_text(&[&id, kind.name(), owner, &room, &member, &detail]),
				row: Row::Reference {
					// Every reference can be released but the caller's own.
					you: act.is_none(),
					id,
					kind,
					owner,
					room,
					member,
					detail,
				},
				retire: act,
			});
		};
		for room in self.rooms.live() {
			for member in room.members.iter().rev() {
				let id = format!("ref-m{}", member.membership.raw());
				if !selected(&id) {
					continue;
				}
				push(
					ReferenceKind::Membership,
					id,
					"room membership",
					room.name.to_string(),
					member.nick.unwrap_or_default().to_string(),
					"membership inbox".into(),
					Some(Act::EndMembership {
						room: room.key.clone(),
						membership: member.membership,
					}),
				);
			}
		}
		for foreign in &self.foreign {
			let (kind, prefix, owner) = if foreign.live {
				(ReferenceKind::ForeignRoom, "ref-f", "foreign room publication")
			} else {
				(
					ReferenceKind::PendingPeering,
					"ref-pending-",
					"pending foreign publication",
				)
			};
			let id = format!("{prefix}{}", foreign.id);
			if !selected(&id) {
				continue;
			}
			push(
				kind,
				id,
				owner,
				foreign.name.clone(),
				String::new(),
				format!("{} publication from {}", foreign.proof, foreign.origin),
				Some(Act::RemoveForeign(foreign.id.clone())),
			);
		}
		for exchange in self.directory.exchanges() {
			let id = format!("ref-x{}", exchange.id);
			if !selected(&id) {
				continue;
			}
			push(
				ReferenceKind::SignalExchange,
				id,
				"signaling exchange",
				String::new(),
				self.session_id(exchange.originator).unwrap_or("").to_string(),
				format!("in-flight exchange {}", exchange.id),
				Some(Act::DropExchange(exchange.id.clone())),
			);
		}
		let registrations: Vec<_> = self.directory.registrations().collect();
		let ids: BTreeMap<&str, &str> = registrations
			.iter()
			.map(|registration| (registration.id.as_str(), registration.nick.as_str()))
			.collect();
		for registration in &registrations {
			for peer in &registration.offered {
				let id = format!("ref-o{}-{peer}", registration.id);
				if !selected(&id) {
					continue;
				}
				let named = ids.get(peer.as_str()).copied().unwrap_or("departed registration");
				push(
					ReferenceKind::OfferedInbox,
					id,
					"directory registration",
					String::new(),
					registration.nick.clone(),
					format!("inbox offered to {named} ({peer})"),
					Some(Act::ReleaseOffered {
						nick: registration.nick.clone(),
						peer: peer.clone(),
					}),
				);
			}
			if registration.signaling {
				let id = format!("ref-s{}", registration.id);
				if !selected(&id) {
					continue;
				}
				push(
					ReferenceKind::Signaling,
					id,
					"directory registration",
					String::new(),
					registration.nick.clone(),
					"WebRTC signaling inbox".into(),
					Some(Act::ReleaseSignaling(registration.nick.clone())),
				);
			}
		}
		for registration in &registrations {
			let id = format!("ref-r{}", registration.id);
			if !selected(&id) {
				continue;
			}
			push(
				ReferenceKind::Registration,
				id,
				"directory registration",
				String::new(),
				registration.nick.clone(),
				"registration inbox and name claim".into(),
				// The caller's own name stays, as its Registration row says.
				(registration.connection != self.caller).then(|| Act::RevokeRegistration(registration.nick.clone())),
			);
		}
		for bridge in &self.irc {
			let publication = &bridge.stewardship.name;
			for member in bridge.members.iter().rev() {
				let id = format!("ref-irc-{publication}-{}", member.id);
				if !selected(&id) {
					continue;
				}
				push(
					ReferenceKind::Membership,
					id,
					"IRC room membership",
					bridge.stewardship.label.clone(),
					member.nick.clone().unwrap_or_default(),
					"membership inbox".into(),
					Some(Act::EndIrcMembership {
						publication: publication.clone(),
						membership: member.id,
					}),
				);
			}
		}
		out
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn a_key_orders_its_list_as_shown_and_keeps_rows_alike_apart() {
		// Rooms: this directory's, then the peered, then the bridged, each by
		// name whatever its case.
		assert!(room_key('0', "zed", "a") < room_key('1', "Alpha", "b"));
		assert!(room_key('1', "zed", "a") < room_key('2', "alpha", "b"));
		assert!(room_key('0', "Alpha", "b") < room_key('0', "beta", "a"));
		assert_ne!(room_key('0', "same", "a"), room_key('0', "same", "b"));
		// References: a membership before the registration that owns it, and
		// one kind by room and member.
		let membership = |room, member, id| reference_key(ReferenceKind::Membership, room, member, id);
		assert!(membership("zed", "zoe", "ref-m9") < reference_key(ReferenceKind::Registration, "", "amy", "ref-r1"));
		assert!(membership("garden", "Zoe", "ref-m1") < membership("Shed", "amy", "ref-m2"));
		assert!(membership("garden", "amy", "ref-m2") < membership("garden", "Zoe", "ref-m1"));
		assert_ne!(
			membership("garden", "amy", "ref-m1"),
			membership("garden", "amy", "ref-m2")
		);
		assert!(
			membership("garden", "zoe", "ref-m1") < membership("garden club", "amy", "ref-m2"),
			"one room's members stay together beside a room whose name begins with its own"
		);
		assert!(named("Amy") < named("bob"));
		assert_ne!(named("amy"), named("Amy"));
		// A room sorts by its label when it has one, as its row shows it.
		assert!(shown_key("~0002", "Alpha", "") < shown_key("~0001", "beta", ""));
		assert!(shown_key("alpha", "", "") < shown_key("~0001", "Beta", ""));
		assert_ne!(shown_key("garden", "", "0"), shown_key("garden", "", "1"));
		assert!(trouble_key(10) < trouble_key(9));
		assert!(trouble_key(u64::MAX) < trouble_key(0));
	}
}
