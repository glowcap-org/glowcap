//! How a secret field prints in `Debug` output.

use core::fmt;

/// Stands in for a secret field when its owner formats with `{:?}`. A logged
/// value then says whether the secret is set and never what it holds.
pub(crate) struct Redacted {
	empty: bool,
}

impl Redacted {
	pub(crate) fn of(secret: &[u8]) -> Self {
		Self {
			empty: secret.is_empty(),
		}
	}
}

impl fmt::Debug for Redacted {
	fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
		f.write_str(if self.empty { "<empty>" } else { "<redacted>" })
	}
}
