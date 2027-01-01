//! Account for the actual retained candidate, including vector spare capacity.
use super::*;
use crate::fields::footprint::{HeapBytes, graph, scalar};

impl<K> HeapBytes for FieldKey<K> {
	fn heap_bytes(&self) -> usize {
		0
	}
}
scalar!(
	Version,
	Connection,
	RoomKind,
	DirectKind,
	Issue,
	crate::room::policy::MembershipKind
);
graph!(Intent { accesses, directories, conversations, invitations, active,
    standing, ignored, operators, operations, peering, history_erasure, archive_shares, bots;
	version, keep_history, connection, archive, archive_control });
graph!(Directory { id, nick, assigned_nick, standing;
	access, name, source, inbox, home, nick_allocation });
graph!(Room { id, directory, name, publication, identity, lines, standing, profile, audience, draft, thread_drafts;
		kind, source, inbox, entering, access, accepted, public_entry, seat, seat_kind, watching, subject, files, moderator,
		control, reconnect });
graph!(Direct { id, directory, peer, introduction, openings, lines, draft; kind, source, access, inbox, closed });
graph!(Introduction { registration, nick, opening; access, name, callback });
graph!(PublicEntry { ; access });
graph!(Invitation { id, directory, label, from; authority, source });
graph!(ReceivedArchive { id, channel, directory, conversation, from; kind, access, source, durable });
graph!(Peering { id, directory, name; room, lease });
graph!(Access { id; access, control, issue });
graph!(Bot { id; link });
graph!(ThreadDraft { word, draft; });
graph!(PostedLine { ; id, handle });
graph!(Operations { connection; kind, handle });
graph!(ConnectionSelection { operation, id; gateway });
impl HeapBytes for RoomNickname {
	fn heap_bytes(&self) -> usize {
		self.text().heap_bytes()
	}
}
impl HeapBytes for InboxSelection {
	fn heap_bytes(&self) -> usize {
		match self {
			Self::Directory { id, nick, .. } => id.heap_bytes() + nick.heap_bytes(),
			Self::Room {
				id,
				directory,
				nickname,
				public_entry,
				publication,
				..
			} => {
				id.heap_bytes()
					+ directory.heap_bytes()
					+ nickname.heap_bytes()
					+ public_entry.heap_bytes()
					+ publication.heap_bytes()
			}
			Self::Direct {
				id,
				directory,
				peer,
				introduction,
				..
			} => id.heap_bytes() + directory.heap_bytes() + peer.heap_bytes() + introduction.heap_bytes(),
		}
	}
}
impl InboxSelection {
	pub fn retained_bytes(&self) -> usize {
		core::mem::size_of::<Self>() + self.heap_bytes()
	}
}
impl HeapBytes for Conversation {
	fn heap_bytes(&self) -> usize {
		match self {
			Self::Room(room) => room.heap_bytes(),
			Self::Direct(direct) => direct.heap_bytes(),
		}
	}
}
impl Intent {
	/// Physical ownership of this candidate, independent of its JSON spelling.
	pub fn retained_bytes(&self) -> usize {
		core::mem::size_of::<Self>().saturating_add(self.heap_bytes())
	}
}
impl Directory {
	/// Physical ownership, using the same exhaustive field accounting as Intent.
	pub fn retained_bytes(&self) -> usize {
		core::mem::size_of::<Self>().saturating_add(self.heap_bytes())
	}
}
