//! This member's own nickname in each room, which a line alone does not carry.
//! Names are compared as Rooms compares nicknames, which is this type's rule.
//! A room line names its sender, and a nickname belongs to a directory, so the
//! name this member answers to in a room comes from the workspace. A line
//! under that name is the bot's own and is never answered.
use rooms_application::{content::session::workspace::Conversation, room::inbox::same_nick};
use rooms_services::session::attached::Snapshot;
use std::collections::BTreeMap;

#[derive(Default)]
pub struct Names {
	/// This member's nickname in each conversation, by conversation id: the
	/// room's own, and for a direct conversation its directory's.
	own: BTreeMap<String, String>,
	/// The other member's nickname in each direct conversation, by id.
	peers: BTreeMap<String, String>,
}

impl Names {
	pub fn of(snapshot: &Snapshot) -> Self {
		let intent = &snapshot.intent;
		let mut names = Self::default();
		let directory_nick = |id: &_| {
			intent
				.directories
				.as_slice()
				.iter()
				.find(|row| row.id == *id)
				.and_then(|row| row.assigned_nick.as_ref().unwrap_or(&row.nick).text().as_str())
		};
		for conversation in intent.conversations.as_slice() {
			match conversation {
				Conversation::Room(room) => {
					if let (Some(id), Some(nick)) = (room.id.text().as_str(), directory_nick(&room.directory)) {
						names.own.insert(id.to_owned(), nick.to_owned());
					}
				}
				Conversation::Direct(direct) => {
					let Some(id) = direct.id.text().as_str() else {
						continue;
					};
					if let Some(nick) = directory_nick(&direct.directory) {
						names.own.insert(id.to_owned(), nick.to_owned());
					}
					if let Some(nick) = direct.peer.text().as_str() {
						names.peers.insert(id.to_owned(), nick.to_owned());
					}
				}
			}
		}
		names
	}

	/// This member's nickname in `conversation`, when the workspace holds one.
	pub fn own(&self, conversation: &str) -> Option<&str> {
		self.own.get(conversation).map(String::as_str)
	}

	/// The other member's nickname in direct conversation `conversation`.
	pub fn peer(&self, conversation: &str) -> Option<&str> {
		self.peers.get(conversation).map(String::as_str)
	}

	/// Whether `from` is this member's nickname in `room`, as Rooms compares
	/// nicknames.
	pub fn is_own(&self, room: &str, from: &str) -> bool {
		self.own.get(room).is_some_and(|nick| same_nick(nick, from))
	}
}

pub(super) fn undeclared_room_name(
	conversations: &[rooms_application::content::session::workspace::Conversation],
) -> Option<&str> {
	conversations.iter().find_map(|row| match row {
		rooms_application::content::session::workspace::Conversation::Room(room)
			if room.profile.kind == rooms_application::room::profile::MemberKind::Undeclared =>
		{
			room.id.text().as_str()
		}
		_ => None,
	})
}
