//! What each saved row asks its worker for, compared with what a worker was
//! started from.
use super::*;

/// One nickname copy per directory, bounded by 32 UTF-16 units and the directory
/// capacity. It outlives the borrowed snapshot so user edits can retire a worker.
/// Assigned nicknames remain output and cannot invalidate this request identity.
#[derive(PartialEq, Eq)]
pub(super) enum Origin {
	Direct {
		directory: workspace::Id,
		peer: workspace::Id,
		access: Option<custody::FieldKey<custody::DirectAccess>>,
		introduction: Option<workspace::Introduction>,
		source: custody::FieldKey<custody::SessionAccess>,
	},
	Directory {
		access: custody::FieldKey<custody::DirectoryAccess>,
		source: custody::FieldKey<custody::SessionAccess>,
		nick: rooms_application::fields::Text<32>,
		allocation: rooms_application::directory::registration::NicknameAllocation,
	},
	Room {
		directory: workspace::Id,
		nickname: workspace::RoomNickname,
		access: Option<custody::FieldKey<custody::RoomAccess>>,
		accepted: Option<custody::FieldKey<custody::AcceptedAccess>>,
		public_entry: Option<workspace::PublicEntry>,
		publication: Option<rooms_application::fields::Text<128, true>>,
		source: custody::FieldKey<custody::SessionAccess>,
	},
}
impl Origin {
	pub(super) fn direct(row: &workspace::Direct) -> Option<Self> {
		if row.closed {
			return None;
		}
		Some(Self::Direct {
			directory: row.directory.clone(),
			peer: row.peer.clone(),
			access: row.access,
			introduction: row.introduction.clone(),
			source: row.source?,
		})
	}
	pub(super) fn directory(row: &workspace::Directory) -> Option<Self> {
		if !row.registers() {
			return None;
		}
		Some(Self::Directory {
			access: row.access,
			source: row.source?,
			nick: row.nick.clone(),
			allocation: row.nick_allocation,
		})
	}
	pub(super) fn room(row: &workspace::Room, directory: &workspace::Directory) -> Option<Self> {
		if !row.requests_membership() {
			return None;
		}
		Some(Self::Room {
			directory: row.directory.clone(),
			nickname: workspace::RoomNickname::of(row, directory),
			access: row.access,
			accepted: row.accepted,
			public_entry: row.public_entry.clone(),
			publication: row.publication.clone(),
			source: row.source?,
		})
	}
}
pub(super) enum Desired<'a> {
	Direct(&'a workspace::Direct),
	Directory(&'a workspace::Directory),
	Room(&'a workspace::Room, &'a workspace::Directory),
}
impl Desired<'_> {
	pub(super) fn origin(&self) -> Result<Origin> {
		match self {
			Self::Direct(row) => Origin::direct(row),
			Self::Directory(row) => Origin::directory(row),
			Self::Room(row, directory) => Origin::room(row, directory),
		}
		.ok_or_else(|| Error::invalid("membership row has no bounded origin"))
	}
	/// Whether a worker started from `origin` keeps its seat until this row's
	/// own worker has one: the same room, asked for under another name or none,
	/// or through another way in.
	pub(super) fn succeeds(&self, origin: &Origin) -> bool {
		self.settled() && self.same_room(origin)
	}
	/// Whether this row is the room `origin` was asked for. A row stays one
	/// room for as long as it has its id, which selects the worker.
	fn same_room(&self, origin: &Origin) -> bool {
		let (Self::Room(row, _), Origin::Room { directory, source, .. }) = (self, origin) else {
			return false;
		};
		row.directory == *directory && row.source == Some(*source)
	}
	pub(super) fn matches(&self, origin: &Origin) -> bool {
		match (self, origin) {
			(Self::Room(row, directory), Origin::Room { nickname, .. }) => {
				self.enters_as(origin) && nickname.matches_directory(row, directory)
			}
			_ => self.enters_as(origin),
		}
	}
	/// Whether `entry` already serves this row, or waits to start what it asks.
	pub(super) fn keeps<P: Tasks>(&self, entry: &Entry<P>) -> bool {
		if entry.is_due() {
			self.same_room(&entry.origin) || self.enters_as(&entry.origin)
		} else {
			self.matches(&entry.origin)
		}
	}
	/// Whether there is a name to enter this row under yet, or none is needed.
	pub(super) fn settled(&self) -> bool {
		match self {
			Self::Room(row, directory) => workspace::RoomNickname::settled(row, directory),
			Self::Direct(_) | Self::Directory(_) => true,
		}
	}
	/// Whether this row still asks for what `origin` asked for, apart from the
	/// name a room is entered under.
	fn enters_as(&self, origin: &Origin) -> bool {
		match (self, origin) {
			(
				Self::Direct(row),
				Origin::Direct {
					directory,
					peer,
					access,
					introduction,
					source,
				},
			) => {
				row.directory == *directory
					&& row.peer == *peer
					&& (introduction.is_some() || row.access == *access)
					&& row.introduction == *introduction
					&& row.source == Some(*source)
			}
			(
				Self::Directory(row),
				Origin::Directory {
					access,
					source,
					nick,
					allocation,
				},
			) => {
				row.access == *access
					&& row.source == Some(*source)
					&& row.nick == *nick
					&& row.nick_allocation == *allocation
			}
			(
				Self::Room(row, _),
				Origin::Room {
					access,
					accepted,
					public_entry,
					publication,
					..
				},
			) => {
				// A listing is entered by its publication. Beside a link the
				// publication only describes the room.
				self.same_room(origin)
					&& (row.public_entry.is_none() || row.publication == *publication)
					&& row.stands_through(*access, *accepted, public_entry.as_ref())
			}
			_ => false,
		}
	}
}
