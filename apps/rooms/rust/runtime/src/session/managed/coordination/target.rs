//! What a membership is named by: the target a report and the registry name
//! it by, the place it holds as the person names that place, and why a row
//! let a membership go.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum MembershipTarget {
	Discovery(String),
	Directory(String),
	Room(String),
	Direct(String),
	/// The leave of a membership a row retired, under the leave's own `id`,
	/// naming the place it leaves and why its row let it go. Its failure and
	/// its answers are its own, so no row ever reads them.
	Leave {
		id: String,
		place: Place,
		retired: Retired,
	},
}
/// Where a row's membership is, as the person names it. A leave names it
/// after its row is gone. A directory is named by its row id and a room by
/// its row's name in that directory. A place decides only which leave a
/// returning row withdraws. What a leave ends is exact either way: a
/// confirmed seat or name is left through its own reference, and a room join
/// whose answer never came is left through the entrance under that join's
/// token. So a leave never ends a seat another join took, even when two rows
/// reach one room under different names.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Place {
	Directory { directory: String },
	Room { directory: String, room: String },
	Direct { directory: String, peer: String },
}
impl Place {
	pub fn directory(&self) -> &str {
		match self {
			Self::Directory { directory } | Self::Room { directory, .. } | Self::Direct { directory, .. } => directory,
		}
	}
	/// The room's name, for a room's place.
	pub fn room(&self) -> Option<&str> {
		match self {
			Self::Room { room, .. } => Some(room),
			Self::Directory { .. } | Self::Direct { .. } => None,
		}
	}
}
/// Why a row let its membership go.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Retired {
	/// The row changed, and its next membership starts beside this leave.
	Changed,
	/// The row is gone or no longer asks for a membership, so this leave
	/// also gives up a room seat its unconfirmed join may hold.
	Removed,
}
/// The kind of membership a target names, which orders the registry.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(super) enum Kind {
	Discovery,
	Directory,
	Room,
	Direct,
	Leave,
}
impl MembershipTarget {
	/// The kind and id the registry keys this target by: a row's id, or a
	/// leave's own.
	pub(super) fn key(&self) -> (Kind, &str) {
		match self {
			Self::Discovery(id) => (Kind::Discovery, id),
			Self::Directory(id) => (Kind::Directory, id),
			Self::Room(id) => (Kind::Room, id),
			Self::Direct(id) => (Kind::Direct, id),
			Self::Leave { id, .. } => (Kind::Leave, id),
		}
	}
	/// The kind and id a report names this target by.
	pub fn parts(&self) -> (&'static str, &str) {
		let (kind, id) = self.key();
		let kind = match kind {
			Kind::Discovery => "discovery",
			Kind::Directory => "directory",
			Kind::Room => "room",
			Kind::Direct => "direct",
			Kind::Leave => "leave",
		};
		(kind, id)
	}
}
