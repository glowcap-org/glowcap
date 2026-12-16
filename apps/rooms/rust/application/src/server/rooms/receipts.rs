//! Receipt selection happens during the ordinary broadcast traversal. Calling
//! connection affects delivery only. Possession still authorizes a delegated post.
use super::{Effects, MembershipKey, Notice, RoomKey, Rooms};

/// A post repeated a name its author's line holds, with other words.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Differs;

/// What a held name answers a repeated post with: the line the first post
/// made and the notice to send again, or the refusal of other words.
pub type Repeated<C, R> = Result<(super::LineKey, Effects<C, R>), Differs>;
use crate::room::message::ChangeKind;

#[derive(Clone, Copy)]
pub struct Delivery<C> {
	pub caller: C,
	pub request: u64,
}
pub(super) struct Retained {
	pub membership: MembershipKey,
	pub request: u64,
	pub normalized: bool,
}
impl<C: Copy + Ord, R: Clone> Rooms<C, R> {
	/// Name the line a post just made and add the name to exactly the posting
	/// subscriber's existing notification. The operation string is bounded by
	/// OperationId. It lives with that one queued event and with the line's
	/// row, where `repeated` finds it. Everyone else shares the ordinary line
	/// representation.
	pub fn correlate(
		&mut self,
		room: &RoomKey,
		membership: MembershipKey,
		caller: C,
		operation: &str,
		line: super::LineKey,
		mutation: &mut super::Mutation<C, R>,
	) where
		R: PartialEq,
	{
		let Some(member) = self.rooms.get(room).and_then(|room| room.member(membership)) else {
			return;
		};
		if member.connection != caller || !crate::room::correlation::valid(operation) {
			return;
		}
		// A name belongs to the first line it named, and a line has one name.
		if let Some(row) = self.lines.get_mut(&line)
			&& row.named.is_none()
			&& let alloc::collections::btree_map::Entry::Vacant(name) =
				self.named.entry(member.author).or_default().entry(operation.into())
		{
			name.insert(line);
			row.named = Some(operation.into());
		}
		for tell in &mut mutation.effects.tells {
			if tell.connection != caller || tell.inbox != member.inbox {
				continue;
			}
			if let Notice::Line { line, marker, files } = &mut tell.notice {
				tell.notice = Notice::CorrelatedLine {
					operation: operation.into(),
					line: line.clone(),
					marker: *marker,
					files: core::mem::take(files),
				};
				break;
			}
		}
	}
	/// The line `membership`'s author already made under `operation`, with the
	/// notification its post would have queued. A named post asks this first:
	/// the room answers a repeated name with the line it made the first time
	/// and changes nothing. The author is the seat's own, so a peer the server
	/// proved is answered across a reconnect, and a connection that proved no
	/// peer only within its seat. A line that was taken back or left the
	/// window holds no name, and a post under its name is a new line.
	///
	/// The repeat must carry the words the line was posted with. Other words
	/// under a held name are refused as [`Differs`], because answering them
	/// with the first line would drop what the sender wrote.
	pub fn repeated(
		&self,
		room: &RoomKey,
		membership: MembershipKey,
		caller: C,
		operation: &str,
		text: &str,
	) -> Option<Repeated<C, R>> {
		let member = self.rooms.get(room)?.member(membership)?;
		if member.connection != caller {
			return None;
		}
		let key = *self.named.get(&member.author)?.get(operation)?;
		let row = self.lines.get(&key).filter(|row| &row.room == room)?;
		if row.posted.as_deref().unwrap_or(&row.shown.text) != text {
			return Some(Err(Differs));
		}
		let mut effects = Effects::default();
		effects.tell(
			caller,
			member.inbox.clone(),
			Notice::CorrelatedLine {
				operation: operation.into(),
				line: row.shown.clone(),
				marker: Some((ChangeKind::Said, row.line.id())),
				files: row.line.files().iter().map(|file| file.blob()).collect(),
			},
		);
		Some(Ok((key, effects)))
	}
	/// A refusal completes only the calling subscriber's retained request.
	/// Delegated callers cannot discard another connection's pending text.
	pub fn reject_delivery(&self, room: &RoomKey, membership: MembershipKey, delivery: Delivery<C>) -> Effects<C, R> {
		let mut effects = Effects::default();
		if let Some(member) = self.rooms.get(room).and_then(|room| room.member(membership))
			&& member.connection == delivery.caller
		{
			effects.tell(
				member.connection,
				member.inbox.clone(),
				Notice::ReceiptRejected(delivery.request),
			);
		}
		effects
	}
	pub(super) fn broadcast_line(
		&self,
		room: &RoomKey,
		effects: &mut Effects<C, R>,
		notice: Notice,
		receipt: Option<Retained>,
	) {
		let Some(room) = self.rooms.get(room) else {
			return;
		};
		for member in &room.members {
			let told = match (&notice, &receipt) {
				(
					Notice::Line {
						line,
						marker: Some((ChangeKind::Said, id)),
						files,
					},
					Some(receipt),
				) if member.key == receipt.membership => Notice::Receipt {
					request: receipt.request,
					line: line.clone(),
					id: *id,
					normalized: receipt.normalized,
					files: files.clone(),
				},
				_ => notice.clone(),
			};
			effects.tell(member.connection, member.inbox.clone(), told);
		}
	}
}
