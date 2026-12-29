//! The bridge credential document a Rooms session keeps, and how a durable
//! document read or write can fail.
use core::{fmt, str};

pub const BRIDGE_SECRETS_FILE: &str = "bridge-secrets.json";
pub const MAX_BRIDGE_SECRETS_BYTES: usize = 768 * 1024;

/// Like the browser's TextDecoder, accept a leading UTF-8 BOM. Absence is
/// represented by the storage adapter, never by accepting a corrupt document.
pub fn bridge_secrets(bytes: &[u8]) -> Result<&str, DocumentError> {
	if bytes.len() > MAX_BRIDGE_SECRETS_BYTES {
		return Err(DocumentError::TooLarge);
	}
	let text = str::from_utf8(bytes).map_err(|_| DocumentError::Utf8)?;
	Ok(without_bom(text))
}

/// Drops one leading UTF-8 byte-order mark, as the TextDecoder does.
pub(crate) fn without_bom(text: &str) -> &str {
	text.trim_prefix('\u{feff}')
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DocumentError {
	TooLarge,
	Utf8,
}

impl fmt::Display for DocumentError {
	fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
		f.write_str(match self {
			Self::TooLarge => "document exceeds its byte ceiling",
			Self::Utf8 => "document is not UTF-8 text",
		})
	}
}
impl core::error::Error for DocumentError {}

/// The outcome of atomically replacing the document. An adapter may
/// report Unchanged only when it knows the stored document did not change.
#[derive(Debug, PartialEq, Eq)]
pub enum WriteFailure<E> {
	Unchanged(E),
	Indeterminate(E),
}
