//! Settings checked by both deployment review and the bot at runtime.
use serde::{Deserialize, Serialize};
use std::path::Path;

/// What a harness may touch. `Safe` lets it read and write inside its working
/// directory and its home, and run the bot's own glowcap actions, and an adapter that cannot
/// hold its harness to that refuses it. `Full` is an operator choice.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Permission {
	#[default]
	Safe,
	Full,
}

impl Permission {
	/// Environment settings may lower an existing grant, never raise it.
	pub fn requires_flag(self, stored: Self) -> bool {
		matches!((stored, self), (Self::Safe, Self::Full))
	}
	/// The name `--permission` takes and `status` shows.
	pub fn as_str(self) -> &'static str {
		match self {
			Self::Safe => "safe",
			Self::Full => "full",
		}
	}
	/// The permission `--permission` names, or none.
	pub fn parse(name: &str) -> Option<Self> {
		match name {
			"safe" => Some(Self::Safe),
			"full" => Some(Self::Full),
			_ => None,
		}
	}
}

/// The most bytes the operator's instructions file may hold.
pub const MAX_INSTRUCTIONS_BYTES: usize = 16_384;

pub fn instructions(path: &Path) -> Result<Option<String>, String> {
	rooms_platform::storage::read(path, MAX_INSTRUCTIONS_BYTES)
		.map_err(|error| format!("cannot be read: {error}"))?
		.map(String::from_utf8)
		.transpose()
		.map_err(|_| "is not UTF-8 text".into())
}
