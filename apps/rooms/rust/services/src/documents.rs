//! Exclusive session-directory custody and cancellable observation of disk work.
mod atomic;
#[cfg(test)]
mod tests;

use rooms_application::documents::{WriteFailure, bridge_secrets};
use std::sync::Arc;
use tokio::task::JoinHandle;

use rooms_platform::storage::Directory;
pub use rooms_platform::storage::StorageError;

pub type Completion = rooms_runtime::documents::Completion<StorageError>;

enum Pending {
	Read(JoinHandle<Result<Option<Vec<u8>>, StorageError>>),
	Write(JoinHandle<Result<(), WriteFailure<StorageError>>>),
}

pub struct DocumentFile {
	directory: Arc<Directory>,
	pending: Option<Pending>,
}

impl DocumentFile {
	/// Reuse the managed startup lease for independent private documents.
	/// This constructor never opens retired session authority or takes a second lock.
	pub fn bridge_secrets(directory: Arc<Directory>) -> Self {
		Self {
			directory,
			pending: None,
		}
	}
	pub fn has_pending(&self) -> bool {
		self.pending.is_some()
	}
	fn require_idle(&self) -> Result<(), StorageError> {
		if self.has_pending() {
			Err(StorageError::Pending)
		} else {
			Ok(())
		}
	}
	/// Cancellation drops only the observer. The owner retains the task until
	/// this method completes, so a later reload cannot race a detached write.
	pub async fn finish_pending(&mut self) -> Option<Completion> {
		let result = match self.pending.as_mut()? {
			Pending::Read(task) => {
				Completion::Read(task.await.unwrap_or_else(|e| Err(StorageError::Worker(e.to_string()))))
			}
			Pending::Write(task) => Completion::Write(
				task.await
					.unwrap_or_else(|e| Err(WriteFailure::Indeterminate(StorageError::Worker(e.to_string())))),
			),
		};
		self.pending = None;
		Some(result)
	}
	pub async fn read(&mut self) -> Result<Option<Vec<u8>>, StorageError> {
		self.require_idle()?;
		let directory = self.directory.clone();
		self.pending = Some(Pending::Read(tokio::task::spawn_blocking(move || {
			atomic::read(directory.path())
		})));
		match self.finish_pending().await {
			Some(Completion::Read(result)) => result,
			_ => Err(StorageError::Worker("document read did not complete as a read".into())),
		}
	}
	/// The bounded encoded buffer moves into the disk worker without a copy.
	pub async fn replace(&mut self, bytes: Vec<u8>) -> Result<(), WriteFailure<StorageError>> {
		self.require_idle().map_err(WriteFailure::Unchanged)?;
		bridge_secrets(&bytes).map_err(|e| WriteFailure::Unchanged(e.into()))?;
		let directory = self.directory.clone();
		self.start_write(move || atomic::replace(&directory, &bytes));
		match self.finish_pending().await {
			Some(Completion::Write(result)) => result,
			_ => Err(WriteFailure::Indeterminate(StorageError::Worker(
				"document write did not complete as a write".into(),
			))),
		}
	}
	fn start_write(&mut self, work: impl FnOnce() -> Result<(), WriteFailure<StorageError>> + Send + 'static) {
		self.pending = Some(Pending::Write(tokio::task::spawn_blocking(work)));
	}
}

impl rooms_runtime::documents::Document for DocumentFile {
	type Error = StorageError;
	fn has_pending(&self) -> bool {
		self.has_pending()
	}
	async fn read(&mut self) -> Result<Option<Vec<u8>>, StorageError> {
		self.read().await
	}
	async fn replace(&mut self, bytes: Vec<u8>) -> Result<(), WriteFailure<StorageError>> {
		self.replace(bytes).await
	}
	async fn finish_pending(&mut self) -> Option<Completion> {
		self.finish_pending().await
	}
}
