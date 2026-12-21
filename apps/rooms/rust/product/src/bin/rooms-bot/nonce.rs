//! A fresh name nothing else holds: 16 random bytes in lowercase hex. A turn
//! token, a file's generation, a checkpoint handle, a reminder operation,
//! and an external agent's session key are each one.
use super::error::Error;

pub fn hex() -> Result<String, Error> {
	let mut bytes = [0; 16];
	rooms_platform::entropy::fill(&mut bytes).map_err(|error| Error::Entropy(error.to_string()))?;
	Ok(rooms_application::fields::lower_hex(&bytes))
}
