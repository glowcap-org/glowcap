//! The diagnostic snapshot: what a holder of the inspect capability reads
//! about this server, as `[kind, name, note]` rows. It names what is
//! published and who is here and never hands out what would let a reader
//! act, so the retained references are the one inventory it omits.
use super::{
	faces::{link_face, stewardship_rows},
	journal::Journal,
};
use crate::{
	directory::creation::RecoveryKey,
	room::authority::Kind,
	server::{directory::Directory, links::Authority, rooms::Rooms},
};
use alloc::{format, string::String, vec::Vec};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Row {
	pub kind: &'static str,
	pub name: String,
	pub note: String,
}

/// One accepted session as the snapshot names it.
pub struct SessionFace {
	pub transport: String,
	pub nick: String,
}

/// Everything the snapshot reads.
pub struct View<'a, C, R> {
	pub rooms: &'a Rooms<C, R>,
	/// The clock the rooms' waits are read against.
	pub now: u64,
	pub directory: &'a Directory<C, R>,
	pub authority: &'a Authority,
	pub sessions: Vec<SessionFace>,
	pub journal: &'a Journal,
	pub irc: &'a [super::operator::inventory::irc::Face<C>],
}

/// What a reader may see a room called. A private room is filed under the key
/// that reopens it, which this capability does not give.
fn called(name: &str, label: &str) -> String {
	match (label, RecoveryKey::accepts(name)) {
		("", true) => "private room".into(),
		("", false) => name.into(),
		_ => label.into(),
	}
}

pub fn snapshot<C: Copy + Ord, R: Clone>(
	view: &View<'_, C, R>,
	link: impl Fn(Kind, &str) -> Option<String>,
) -> Vec<Row> {
	let mut rows = Vec::new();
	let mut row = |kind: &'static str, name: String, note: String| rows.push(Row { kind, name, note });
	row("directory", crate::directory::NAME.into(), "published bootstrap".into());
	for room in view.rooms.live() {
		let place = if room.listed { "listed" } else { "private" };
		row(
			"room",
			room.name.into(),
			format!("{place}, {} here", room.members.len()),
		);
		for nick in room.members.iter().filter_map(|member| member.nick) {
			row("occupant", nick.into(), format!("in {}", room.name));
		}
	}
	for bridge in view.irc {
		let name = &bridge.stewardship.label;
		row(
			"room",
			name.clone(),
			format!("listed IRC bridge, {} Rooms readers", bridge.members.len()),
		);
		for (nick, member) in bridge
			.members
			.iter()
			.filter_map(|member| Some((member.nick.clone()?, member)))
		{
			row("occupant", nick, format!("in {name}, {}", member.state));
		}
		row("link", name.clone(), "listed, durable publication active".into());
	}
	for registration in view.directory.registrations() {
		row(
			"registration",
			registration.nick,
			format!("{} inboxes offered", registration.offered.len()),
		);
	}
	for name in view.authority.linked_rooms() {
		let face = link_face(view.rooms, view.authority, name);
		row(
			"link",
			called(&face.name, &face.label),
			format!("{}, durable publication active", face.visibility.name()),
		);
	}
	// The server's rows read "issued" from its authority, since a link that
	// stands may not route for this caller. An IRC bridge publishes its own.
	let stewards = stewardship_rows(view.rooms, view.authority, link, view.now);
	let issued = stewards
		.iter()
		.map(|own| (own, view.authority.has_steward(&own.name)))
		.chain(
			view.irc
				.iter()
				.map(|bridge| (&bridge.stewardship, bridge.stewardship.steward.is_some())),
		);
	for (stewardship, issued) in issued {
		row(
			"moderator",
			called(&stewardship.name, &stewardship.label),
			if issued {
				"moderator capability issued".into()
			} else {
				"no moderator capability issued".into()
			},
		);
	}
	for session in &view.sessions {
		row(
			"session",
			session.transport.clone(),
			if session.nick.is_empty() {
				"no registered nickname".into()
			} else {
				format!("registered as {}", session.nick)
			},
		);
	}
	for entry in view.journal.rows() {
		row(
			"trouble",
			entry.source.clone(),
			if entry.count > 1 {
				format!("{} ×{}", entry.reason, entry.count)
			} else {
				entry.reason.clone()
			},
		);
	}
	rows
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::{
		directory::registration::Id,
		room::policy::RoomPolicy,
		server::{
			document::Document,
			rooms::{Fresh, Open},
		},
	};

	#[test]
	fn no_row_carries_the_key_that_reopens_a_private_room() {
		let managed_key = RecoveryKey::from_entropy([1; 16]);
		let managed = managed_key.as_str();
		let authority = Authority::read(&Document::fresh([1; 32], [2; 32]))
			.unwrap()
			.remembered(managed, true, true, None)
			.unwrap()
			.expect("links to record");
		let mut rooms = Rooms::<u8, u8>::new(None, Default::default());
		let private_key = RecoveryKey::from_entropy([3; 16]);
		let live = String::from(private_key.as_str());
		let ask = Open {
			name: "Study",
			policy: RoomPolicy::Private,
			recovery: None,
			managed: false,
		};
		let fresh = Fresh {
			entry_id: Id::parse("00000001-0000-4000-8000-000000000000").unwrap(),
			private_key,
		};
		rooms.open(1, ask, fresh, &authority, 0).unwrap();
		let view = View {
			rooms: &rooms,
			now: 0,
			directory: &Directory::default(),
			authority: &authority,
			sessions: Vec::new(),
			journal: &Journal::default(),
			irc: &[],
		};
		let rows = snapshot(&view, |_, _| None);
		assert!(rows.iter().any(|row| row.kind == "link" && row.name == "private room"));
		assert!(
			rows.iter()
				.any(|row| row.kind == "moderator" && row.name == "private room")
		);
		for row in rows {
			for key in [managed, live.as_str()] {
				assert!(!row.name.contains(key) && !row.note.contains(key), "{row:?}");
			}
		}
	}
}
