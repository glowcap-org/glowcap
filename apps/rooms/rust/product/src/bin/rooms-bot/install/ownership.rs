//! A v1 stamp identifies the file Glowcap generated for one service and
//! detects edits. It is a checksum, not authentication against another writer
//! with the user's authority. Keep recognizing this stamp if templates change.
use sha2::{Digest, Sha256};

pub(super) struct Stamp {
	prefix: &'static str,
	suffix: &'static str,
}

impl Stamp {
	pub(super) const fn new(prefix: &'static str, suffix: &'static str) -> Self {
		Self { prefix, suffix }
	}

	pub(super) fn seal(&self, id: &str, body: &str) -> String {
		let checksum = checksum(id, body.as_bytes());
		format!("{}{checksum}{}\n{body}", self.prefix, self.suffix)
	}

	pub(super) fn recognizes(&self, id: &str, bytes: &[u8]) -> bool {
		let Some(rest) = bytes.strip_prefix(self.prefix.as_bytes()) else {
			return false;
		};
		let Some(newline) = rest.iter().position(|byte| *byte == b'\n') else {
			return false;
		};
		let Some(stored) = rest[..newline].strip_suffix(self.suffix.as_bytes()) else {
			return false;
		};
		stored.len() == 64 && stored == checksum(id, &rest[newline + 1..]).as_bytes()
	}
}

fn checksum(id: &str, body: &[u8]) -> String {
	let mut hash = Sha256::new();
	hash.update(id);
	hash.update([0]);
	hash.update(body);
	rooms_application::fields::lower_hex(&hash.finalize())
}
