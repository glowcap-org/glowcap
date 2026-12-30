//! Bounded reads of the file bytes an archive write stores.
use crate::Error;
use rooms_application::files::FileDescription;
pub use rooms_glowcap::client::files::capture::Chunk;
use std::future::Future;
pub trait Source {
	fn description(&self) -> &FileDescription;
	fn read(&self, offset: u64, length: usize) -> impl Future<Output = Result<Chunk, Error>>;
}
/// Bytes already captured from their source: every read answers from memory,
/// so the only way a read fails is a span outside what was captured.
impl Source for rooms_glowcap::client::files::capture::Captured {
	fn description(&self) -> &FileDescription {
		self.description()
	}
	async fn read(&self, offset: u64, length: usize) -> Result<Chunk, Error> {
		self.span(offset, length).map_err(Error::invalid)
	}
}
