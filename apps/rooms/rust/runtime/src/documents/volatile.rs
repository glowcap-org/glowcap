//! A credential document that lives only as long as its owner, for tests.
use super::*;
use rooms_application::documents::{DocumentError, bridge_secrets};

#[derive(Default)]
pub(crate) struct VolatileDocument(Option<Vec<u8>>);
impl Document for VolatileDocument {
	type Error = DocumentError;
	fn has_pending(&self) -> bool {
		false
	}
	async fn read(&mut self) -> Result<Option<Vec<u8>>, DocumentError> {
		Ok(self.0.clone())
	}
	async fn replace(&mut self, bytes: Vec<u8>) -> Result<(), WriteFailure<DocumentError>> {
		bridge_secrets(&bytes).map_err(WriteFailure::Unchanged)?;
		self.0 = Some(bytes);
		Ok(())
	}
	async fn finish_pending(&mut self) -> Option<Completion<DocumentError>> {
		None
	}
}
