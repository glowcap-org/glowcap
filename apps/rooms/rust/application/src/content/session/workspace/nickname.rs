//! Room membership follows the current directory assignment, independently of
//! a pending request to change it. Replacement registrations require a new seat.
use super::{Directory, Id, Intent, Reconnect, Room, custody::FieldKey};
use crate::{content::session::custody::DirectoryName, fields::Text};
use serde::{Deserialize, Serialize};

/// One bounded nickname copy per room worker or callback selection. It survives
/// the borrowed workspace so replacement of the assigned name or its exact
/// registration fences the old seat. No directory payload or authority is copied.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct RoomNickname {
	nick: Text<32>,
	registration: Option<FieldKey<DirectoryName>>,
}
impl RoomNickname {
	pub fn select(intent: &Intent, room: &Room) -> Option<Self> {
		Self::directory(intent, &room.directory).map(|directory| Self::of(room, directory))
	}
	pub fn directory<'a>(intent: &'a Intent, id: &Id) -> Option<&'a Directory> {
		intent.directories.as_slice().iter().find(|row| row.id == *id)
	}
	/// The name `room` is entered under. One entered to watch takes none, so a
	/// change of name in its directory leaves that seat alone.
	pub fn of(room: &Room, directory: &Directory) -> Self {
		if room.reconnect == Reconnect::Watching {
			return Self {
				nick: Text::default(),
				registration: None,
			};
		}
		Self {
			nick: directory.assigned_nick.as_ref().unwrap_or(&directory.nick).clone(),
			registration: directory.name,
		}
	}
	/// A registering directory has no assignment for a room to follow until its
	/// registration lands, so a seat taken before then is fenced when it does.
	/// A room entered to watch follows none.
	pub fn settled(room: &Room, directory: &Directory) -> bool {
		room.reconnect == Reconnect::Watching || directory.name.is_some() || !directory.registers()
	}
	pub fn matches(&self, intent: &Intent, room: &Room) -> bool {
		Self::directory(intent, &room.directory).is_some_and(|directory| self.matches_directory(room, directory))
	}
	/// A seat held under no name stands while its directory registers one,
	/// because there is nothing to join under until then.
	pub fn matches_directory(&self, room: &Room, directory: &Directory) -> bool {
		*self == Self::of(room, directory) || (self.nick == Text::default() && !Self::settled(room, directory))
	}
	pub fn text(&self) -> &Text<32> {
		&self.nick
	}
}
