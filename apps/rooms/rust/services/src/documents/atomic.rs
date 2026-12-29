use super::{Directory, StorageError};
use rooms_application::documents::{BRIDGE_SECRETS_FILE, MAX_BRIDGE_SECRETS_BYTES, WriteFailure, bridge_secrets};
use std::path::Path;

pub(super) fn read(directory: &Path) -> Result<Option<Vec<u8>>, StorageError> {
	let Some(mut bytes) =
		rooms_platform::storage::read(&directory.join(BRIDGE_SECRETS_FILE), MAX_BRIDGE_SECRETS_BYTES)?
	else {
		return Ok(None);
	};
	bridge_secrets(&bytes)?;
	if bytes.starts_with(b"\xef\xbb\xbf") {
		bytes.drain(..3);
	}
	Ok(Some(bytes))
}

pub(super) fn replace(directory: &Directory, bytes: &[u8]) -> Result<(), WriteFailure<StorageError>> {
	rooms_platform::storage::atomic::replace(directory, BRIDGE_SECRETS_FILE, core::iter::once(bytes))
}
