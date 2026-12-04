//! Custody of the server document. A state directory is leased for the
//! server's life, and `rooms.json` is read whole and adopted, or minted once
//! with fresh entropy and written atomically before anything is published.
//! Without a state directory the document lives for the process alone:
//! a fresh identity each start, and every change kept in memory.
use super::error::Error;
use rooms_application::{
	documents::WriteFailure,
	server::{
		document::{self, Document},
		links::Authority,
	},
};
use rooms_platform::storage::{self, Directory, StorageError};
use std::{path::PathBuf, sync::Arc};

/// The leased state directory, when there is one, and the authority read
/// from its document.
pub struct ServerState {
	lease: Option<Arc<Directory>>,
	pub authority: Authority,
	uncertain: bool,
	pending_history_delete: Option<String>,
}

/// Lease `path` and adopt its document, minting one when none is there, or
/// mint a process-local one. Disk work runs off the capability executor.
pub async fn open(path: Option<PathBuf>) -> Result<ServerState, Error> {
	let Some(path) = path else {
		let document = fresh()?;
		return Ok(ServerState {
			lease: None,
			authority: Authority::read(&document)?,
			uncertain: false,
			pending_history_delete: None,
		});
	};
	let (lease, document) = tokio::task::spawn_blocking(move || open_blocking(path))
		.await
		.map_err(|e| Error::Worker(e.to_string()))??;
	Ok(ServerState {
		lease: Some(Arc::new(lease)),
		authority: Authority::read(&document)?,
		uncertain: false,
		pending_history_delete: document.pending_history_delete,
	})
}

fn fresh() -> Result<Document, Error> {
	let (mut seed, mut secret) = ([0u8; document::KEY_BYTES], [0u8; document::KEY_BYTES]);
	rooms_platform::entropy::fill(&mut seed)
		.map_err(|e| Error::refused(format!("drawing the identity seed failed: {e}")))?;
	rooms_platform::entropy::fill(&mut secret)
		.map_err(|e| Error::refused(format!("drawing the room-link secret failed: {e}")))?;
	Ok(Document::fresh(seed, secret))
}

fn open_blocking(path: PathBuf) -> Result<(Directory, Document), Error> {
	let directory = Directory::open(path, ".rooms-server.lock")?;
	let file = directory.path().join(document::FILE);
	let document = match storage::read(&file, document::MAX_BYTES)? {
		Some(bytes) => std::str::from_utf8(&bytes)
			.map_err(|_| document::Error::Json)
			.and_then(|text| Document::decode(text.trim_prefix('\u{feff}')))
			.map_err(|cause| Error::DocumentAt { file, cause })?,
		None => {
			let fresh = fresh()?;
			write_blocking(&directory, &fresh)?;
			fresh
		}
	};
	Ok((directory, document))
}

fn encoded(document: &Document) -> Result<String, Error> {
	let mut text = document.encode()?;
	text.push('\n');
	Ok(text)
}

fn write_blocking(directory: &Directory, document: &Document) -> Result<(), Error> {
	let text = encoded(document)?;
	storage::atomic::replace(directory, document::FILE, std::iter::once(text.as_bytes()))?;
	Ok(())
}

impl ServerState {
	/// No mutation may publish from a stale authority snapshot, including
	/// idempotent issuance that would otherwise skip a disk write.
	pub(super) fn require_current(&self) -> Result<(), Error> {
		if self.uncertain || self.pending_history_delete.is_some() {
			Err(Error::refused(
				"the room authority document requires restart reconciliation",
			))
		} else {
			Ok(())
		}
	}
	/// The leased state directory, for the other documents kept beside the
	/// server's own.
	pub fn directory(&self) -> Option<Arc<Directory>> {
		self.lease.clone()
	}
	/// Persist `next`'s document, then adopt it. The old authority stands
	/// until the write has succeeded. An uncertain replacement prevents further
	/// writes until startup reloads the authoritative document.
	pub async fn install(&mut self, next: Authority) -> Result<(), Error> {
		self.require_current()?;
		self.replace(next, None).await
	}

	pub(super) async fn install_forget(&mut self, next: Authority, room: String) -> Result<(), Error> {
		self.require_current()?;
		let pending = self.lease.is_some().then_some(room);
		self.replace(next, pending).await
	}

	pub(super) fn pending_history_delete(&self) -> Option<&str> {
		self.pending_history_delete.as_deref()
	}

	/// Called after the history writer has made the unlink durable.
	pub(super) async fn complete_history_delete(&mut self) -> Result<(), Error> {
		if self.pending_history_delete.is_some() {
			self.replace(self.authority.clone(), None).await?;
		}
		Ok(())
	}

	async fn replace(&mut self, next: Authority, pending_history_delete: Option<String>) -> Result<(), Error> {
		if let Some(lease) = &self.lease {
			let lease = lease.clone();
			let mut document = next.document();
			document.pending_history_delete = pending_history_delete.clone();
			let text = encoded(&document)?;
			match tokio::task::spawn_blocking(move || {
				storage::atomic::replace(&lease, document::FILE, [text.as_bytes()])
			})
			.await
			{
				Ok(Ok(())) => {}
				Ok(Err(WriteFailure::Unchanged(error))) => return Err(error.into()),
				Ok(Err(WriteFailure::Indeterminate(error))) => {
					self.uncertain = true;
					return Err(Error::refused(format!(
						"the room authority write is uncertain; restart to reconcile it: {error}"
					)));
				}
				Err(error) => {
					self.uncertain = true;
					return Err(Error::refused(format!(
						"the room authority writer failed; restart to reconcile it: {error}"
					)));
				}
			}
		}
		self.authority = next;
		self.pending_history_delete = pending_history_delete;
		Ok(())
	}
}

impl From<WriteFailure<StorageError>> for Error {
	fn from(failure: WriteFailure<StorageError>) -> Self {
		match failure {
			WriteFailure::Unchanged(e) | WriteFailure::Indeterminate(e) => Self::from(e),
		}
	}
}
