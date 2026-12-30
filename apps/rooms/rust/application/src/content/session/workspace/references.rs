//! Intent selects exact typed custody fields. Validation and local retirement
//! share this borrowed walk. Effect receipts own their independent occurrences.
use super::{Conversation, Directory, Intent, Invitation, InvitationAuthority, PostedLine};
use crate::content::session::custody::{Coordinate, Custody, References, Role};

impl Directory {
	/// Validation and retirement share every exact directory selection.
	pub fn coordinates(&self) -> impl Iterator<Item = Coordinate> {
		[
			Some(Coordinate::new(Role::DirectoryAccess, self.access)),
			self.name.map(|key| Coordinate::new(Role::DirectoryName, key)),
			self.source.map(|key| Coordinate::new(Role::SessionAccess, key)),
			self.inbox.map(|key| Coordinate::new(Role::DirectoryInbox, key)),
		]
		.into_iter()
		.flatten()
	}
}
impl Conversation {
	/// Borrow this row's selections without restoring any capability or copying
	/// its payload. The fixed optional slots stay on the stack.
	pub fn coordinates(&self) -> impl Iterator<Item = Coordinate> + '_ {
		let (fields, lines): ([Option<Coordinate>; 10], &[PostedLine]) = match self {
			Self::Room(room) => (
				[
					room.access.map(|key| Coordinate::new(Role::RoomAccess, key)),
					room.accepted.map(|key| Coordinate::new(Role::AcceptedAccess, key)),
					room.seat.map(|key| Coordinate::new(Role::RoomSeat, key)),
					room.subject.map(|key| Coordinate::new(Role::RoomSubject, key)),
					room.files.map(|key| Coordinate::new(Role::RoomFiles, key)),
					room.moderator.map(|key| Coordinate::new(Role::RoomAccess, key)),
					room.control.map(|key| Coordinate::new(Role::RoomControl, key)),
					room.source.map(|key| Coordinate::new(Role::SessionAccess, key)),
					room.inbox.map(|key| Coordinate::new(Role::RoomInbox, key)),
					room.public_entry
						.as_ref()
						.map(|entry| Coordinate::new(Role::DirectoryAccess, entry.access)),
				],
				room.lines.as_slice(),
			),
			Self::Direct(direct) => (
				[
					direct.access.map(|key| Coordinate::new(Role::DirectAccess, key)),
					direct.source.map(|key| Coordinate::new(Role::SessionAccess, key)),
					direct.inbox.map(|key| Coordinate::new(Role::DirectInbox, key)),
					None,
					None,
					None,
					None,
					None,
					None,
					None,
				],
				direct.lines.as_slice(),
			),
		};
		fields
			.into_iter()
			.flatten()
			.chain(lines.iter().map(|line| Coordinate::new(Role::Line, line.handle)))
			.chain(
				match self {
					Self::Direct(row) => row.introduction.as_ref(),
					_ => None,
				}
				.into_iter()
				.flat_map(|witness| {
					[
						Coordinate::new(Role::DirectoryAccess, witness.access),
						Coordinate::new(Role::DirectoryName, witness.name),
						Coordinate::new(Role::DirectoryInbox, witness.callback),
					]
				}),
			)
	}
}
impl Intent {
	/// Acquisition owns retirement of removed selections, independently of its
	/// bounded ingress page. The caller must hold ManageCustody and ReplaceWorkspace.
	/// One fixed-capacity scalar index of the candidate's occurrences replaces a
	/// full candidate walk per old field. Decoded row/line bounds cap its length.
	/// Count * size_of::<Coordinate>() owns the scratch bytes. It borrows no
	/// payload and dies in this callback, while old intent backing moves intact.
	/// Aliases selected by the candidate and unselected independent imports stay.
	/// Receipts own separate occurrences and are never consulted or released here.
	/// A directory renamed under the registration it holds takes its rooms' seats
	/// with it, as choosing a nickname does (`local::departure::retire_seats`).
	pub fn replace_configuration_retiring<R: References>(
		&mut self,
		mut next: Self,
		custody: &mut Custody<R>,
	) -> Result<(), super::InvalidIntent> {
		self.check_configuration(&next)?;
		next.validate(custody)?;
		if *self == next {
			return Ok(());
		}
		for row in next.directories.as_slice() {
			let renamed = self.directories.as_slice().iter().any(|held| {
				held.id == row.id
					&& held.name == row.name
					&& !super::RoomNickname::from_directory(held).matches_directory(row)
			});
			if !renamed {
				continue;
			}
			for conversation in next.conversations.as_mut_slice() {
				if let Conversation::Room(room) = conversation
					&& room.directory == row.id
				{
					room.retire_seat();
				}
			}
		}
		let order = |coordinate: &Coordinate| {
			(
				coordinate.role as usize,
				coordinate.key.slot().get(),
				coordinate.key.generation().get(),
			)
		};
		let mut selected = alloc::vec::Vec::with_capacity(next.coordinates().count());
		selected.extend(next.coordinates());
		selected.sort_unstable_by_key(order);
		selected.dedup();
		let previous = core::mem::replace(self, next);
		for coordinate in previous.coordinates() {
			if selected.binary_search_by_key(&order(&coordinate), order).is_err() {
				custody.remove(coordinate);
			}
		}
		Ok(())
	}
	/// Enumerate every custody selection in this intent. Coordinates describe
	/// already held fields. The walk neither grants nor restores authority.
	pub fn coordinates(&self) -> impl Iterator<Item = Coordinate> + '_ {
		self.directories
			.as_slice()
			.iter()
			.flat_map(Directory::coordinates)
			.chain(self.conversations.as_slice().iter().flat_map(Conversation::coordinates))
			.chain(self.invitations.as_slice().iter().flat_map(Invitation::coordinates))
			.chain(self.peering.as_slice().iter().flat_map(|row| {
				[
					Coordinate::new(Role::RoomAccess, row.room),
					Coordinate::new(Role::PublicationLease, row.lease),
				]
			}))
			.chain(self.archive.map(|key| Coordinate::new(Role::ArchiveAccess, key)))
			.chain(
				self.archive_control
					.map(|key| Coordinate::new(Role::ArchiveControl, key)),
			)
			.chain(
				self.archive_shares
					.as_slice()
					.iter()
					.flat_map(super::ReceivedArchive::coordinates),
			)
			.chain(
				self.operators
					.as_slice()
					.iter()
					.map(|&key| Coordinate::new(Role::Operator, key)),
			)
			.chain(self.operations.as_slice().iter().map(|row| row.handle))
			.chain(self.bots.as_slice().iter().map(super::Bot::coordinate))
			.chain(self.accesses.as_slice().iter().flat_map(|row| {
				[
					row.access.map(|key| Coordinate::new(Role::SessionAccess, key)),
					row.control.map(|key| Coordinate::new(Role::SessionControl, key)),
				]
				.into_iter()
				.flatten()
			}))
	}
}
impl InvitationAuthority {
	pub fn coordinate(self) -> Coordinate {
		match self {
			Self::Offer(key) => Coordinate::new(Role::Offer, key),
			Self::RoomAccess(key) => Coordinate::new(Role::RoomAccess, key),
		}
	}
}
impl Invitation {
	pub fn coordinates(&self) -> impl Iterator<Item = Coordinate> {
		[
			Some(self.authority.coordinate()),
			self.source.map(|key| Coordinate::new(Role::SessionAccess, key)),
		]
		.into_iter()
		.flatten()
	}
}
