//! The workspace names a room's seat only while a worker here sits in it.
//!
//! A worker leaves its room when the row asks for another membership, such as
//! after a change of nickname, and it can end by itself, as when its grant is
//! revoked. The seat is then over, whatever comes next, and a row still naming
//! it would show its room as joined. The registry of workers owns that rule,
//! so it clears those seats with the session's own authority, in one write.
use super::*;
use rooms_glowcap::client::workspace::Workspace;

impl<P: Tasks + Deadline + Clone + 'static> Memberships<P> {
	/// The room `row` names a seat that no worker here holds.
	fn left(&self, row: &workspace::Room) -> bool {
		row.seat.is_some()
			&& row.id.text().as_str().is_some_and(|id| {
				!matches!(
					self.entries.get(&MembershipTarget::Room(id.into())),
					Some(Entry {
						worker: Worker::Running(_),
						..
					})
				)
			})
	}
	/// The rooms of `intent` whose seat is over.
	pub(super) fn left_rooms(&self, intent: &workspace::Intent) -> Vec<MembershipTarget> {
		if !self.kinds.rooms {
			return Vec::new();
		}
		let rows = intent.conversations.as_slice().iter();
		rows.filter_map(|row| match row {
			workspace::Conversation::Room(row) if self.left(row) => {
				row.id.text().as_str().map(|id| MembershipTarget::Room(id.into()))
			}
			_ => None,
		})
		.collect()
	}
	/// Clear every such seat, and answer the workspace as it then stands. Each
	/// room keeps its entrance, its choice to rejoin and its posted lines.
	pub(super) async fn clear_left_seats(&self, session: &Session<P>) -> Result<workspace::Intent> {
		let writer = &session.state.writer;
		let workspace = Workspace::local(writer.host.clone(), session.state.platform.clone(), writer.root()?);
		loop {
			let mut snapshot = workspace.snapshot().await?;
			let mut changed = false;
			for row in snapshot.intent.conversations.as_mut_slice() {
				if let workspace::Conversation::Room(row) = row
					&& self.left(row)
				{
					row.retire_seat();
					changed = true;
				}
			}
			if !changed {
				return Ok(snapshot.intent);
			}
			let cleared = workspace.prepare_acquisition(snapshot.revision, Vec::new(), &[], &snapshot.intent)?;
			match cleared.submit().await {
				Ok(()) => return Ok(snapshot.intent),
				// Another change landed first, so the rows are read again.
				Err(rooms_glowcap::client::Error::WorkspaceConflict) => {}
				Err(failure) => return Err(failure.into()),
			}
		}
	}
}
