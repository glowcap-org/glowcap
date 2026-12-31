//! A worker's leased fields leave its row when the exporter is lost or the room
//! puts the member out. Only the exact fields it leased go.
use super::*;

impl<P: Tasks + Deadline + Clone + 'static> Worker<P> {
	pub(super) async fn observe_direct_connection(&mut self, operation: &str) -> Result<bool> {
		if !matches!(self.selected, workspace::InboxSelection::Direct { .. }) {
			return Ok(true);
		}
		let selection = serde_json::to_string(&self.selected).map_err(|_| loam::refusal("invalid direct selection"))?;
		let args = [
			self.writer.root()?.into(),
			selection.into(),
			self.inbox.reference().clone().into(),
			operation.into(),
		];
		let writer = self.writer.clone();
		let endpoint = self.workspace.reference().clone();
		Ok(self
			.stage(|| async {
				writer
					.host
					.send(&endpoint, "observe-direct-connection", &args)
					.await
					.map_err(|failure| failure.with_context("observing the direct route exporter"))
			})
			.await?
			.is_some())
	}
	/// Replacing callback/source custody retires its worker, while the open
	/// conversation can still use the same channel through its successor. Only
	/// closing or removing the conversation authorizes transport retirement.
	pub(super) async fn direct_retired(&self) -> Result<bool> {
		let workspace::InboxSelection::Direct { id, .. } = &self.selected else {
			return Ok(false);
		};
		let root = Workspace::local(self.writer.host.clone(), self.platform.clone(), self.writer.root()?);
		let snapshot = root.owner_snapshot(&self.writer.root()?).await.map_err(Error::from)?;
		Ok(!snapshot
			.intent
			.conversations
			.as_slice()
			.iter()
			.any(|row| matches!(row, workspace::Conversation::Direct(row) if row.id == *id && !row.closed)))
	}
	/// Whether the person left the room this worker holds a seat in: its row
	/// is gone, or asks for no seat. A session that is ending, or a row that
	/// cannot be read, leaves nothing.
	pub(super) async fn room_left(&self) -> bool {
		let workspace::InboxSelection::Room { id, .. } = &self.selected else {
			return false;
		};
		let Ok(owner) = self.writer.root() else { return false };
		let root = Workspace::local(self.writer.host.clone(), self.platform.clone(), owner.clone());
		root.owner_snapshot(&owner).await.is_ok_and(|snapshot| {
			!snapshot.intent.conversations.as_slice().iter().any(
				|row| matches!(row, workspace::Conversation::Room(row) if row.id == *id && row.requests_membership()),
			)
		})
	}
	/// Give up what this worker leased in the row, when it has to. A refused
	/// write leaves the reason for the next cleanup.
	pub(super) async fn expire(&mut self) -> Result<()> {
		if let Some(expiry) = self.expiry {
			self.expire_lease(expiry).await?;
			self.expiry = None;
		}
		Ok(())
	}
	async fn expire_lease(&mut self, expiry: Expiry) -> Result<()> {
		let Some(lease) = self.lease else { return Ok(()) };
		self.recovery.recover();
		loop {
			let mut snapshot = self
				.workspace
				.owner_snapshot(&self.writer.root()?)
				.await
				.map_err(Error::from)?;
			let mut changed = false;
			match lease {
				Lease::Direct => {
					for row in snapshot.intent.conversations.as_mut_slice() {
						if let workspace::Conversation::Direct(row) = row
							&& self.selected.owns_direct_inbox(row)
						{
							row.retire_connection();
							changed = true;
						}
					}
				}
				Lease::Directory(name) => {
					for row in snapshot.intent.directories.as_mut_slice() {
						if row.name == Some(name) {
							row.retire_connection();
							changed = true;
						}
					}
				}
				Lease::Room(seat) => {
					let workspace::InboxSelection::Room { inbox, .. } = &self.selected else {
						return Ok(());
					};
					for row in snapshot.intent.conversations.as_mut_slice() {
						let workspace::Conversation::Room(row) = row else {
							continue;
						};
						let held = row.seat == Some(seat);
						match expiry {
							Expiry::ConnectionLost if held => row.retire_connection(),
							// The room can end a seat before the row has saved it.
							Expiry::PutOut if held || row.entering == Some(*inbox) => row.put_out(),
							_ => continue,
						}
						changed = true;
					}
				}
			}
			if !changed {
				return Ok(());
			}
			// Configuration replacement retires every now-unselected coordinate
			// without a second field inventory. Durable entrance, control, source,
			// history and explicit reconnect choice stay in their existing rows.
			let acquisition = self.workspace.prepare_owner_acquisition(
				&self.writer.root()?,
				snapshot.revision,
				Vec::new(),
				&[],
				&snapshot.intent,
			)?;
			drop(snapshot);
			loop {
				match acquisition.submit().await {
					Ok(()) => return Ok(()),
					Err(rooms_glowcap::client::Error::WorkspaceConflict) => break,
					Err(failure) => {
						// Keep this exact candidate through uncertainty. Only proved
						// conflict permits preparation against a newer revision.
						self.finished.send_replace(Some(Err(Error::from(failure))));
						tokio::select! {
							_ = self.stopping.changed() => {},
							_ = self.retrying.changed() => {},
						}
					}
				}
			}
		}
	}
}
