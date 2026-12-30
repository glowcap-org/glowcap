//! Deferred attachment selection and reads remain owned by the archive worker.
use super::super::shared_blobs::{Request, Selection};
use super::*;
use glowcap::Ref;
use rooms_application::archive::{Access, Facet};
impl<B: Backend, P: Platform> Worker<B, P> {
	pub(super) async fn shared_reader(&mut self, request: &Request<P>) -> Result<Ref, Error> {
		self.local_ready().await?;
		let reader = match &request.selection {
			Selection::Attachment(reader) => reader.clone(),
			Selection::Digest { scope, digest } => {
				self.backend
					.blob_reader(
						Facet::new(scope.clone(), Access::Read).map_err(Error::invalid_by)?,
						digest.clone(),
					)
					.await?
			}
		};
		request
			.work
			.spawn_reader(&request.host, request.session.as_ref(), reader)
	}
	pub(super) async fn shared_read(&mut self, reader: &Reader, offset: u64, maximum: usize) -> Result<Vec<u8>, Error> {
		self.local_ready().await?;
		let bytes = self.backend.read_blob(reader.clone(), offset, maximum).await?;
		crate::archive::checked_bytes(bytes, maximum)
	}
}
