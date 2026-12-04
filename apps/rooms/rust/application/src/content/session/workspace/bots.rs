//! Bots this person operates. Each row holds one bot's operator link as its
//! own reference (ADR-0078). The link reaches a share the bot's session hosts,
//! so the page reads it back from storage and follows it without dialing the
//! bot first, and a bot that is offline still lists and can be forgotten.
use super::{FieldKey, Id, Intent, InvalidIntent, custody};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

/// How many operator links one workspace keeps.
pub const MAX_BOTS: usize = 64;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Bot {
	pub id: Id,
	pub link: FieldKey<custody::BotOperator>,
}
impl Bot {
	/// The row id that keeps `link`: a digest of the link's exact text, so
	/// saving a link this workspace already keeps finds its row instead of
	/// adding a second one.
	pub fn id_for(link: &str) -> Result<Id, &'static str> {
		let mut hash = Sha256::new();
		hash.update(b"rooms-bot-operator-v1");
		hash.update(link.as_bytes());
		Id::new(crate::fields::lower_hex(&hash.finalize()).into()).ok_or("Invalid bot row identity")
	}
	pub fn coordinate(&self) -> custody::Coordinate {
		custody::Coordinate::new(custody::Role::BotOperator, self.link)
	}
}
impl Intent {
	/// Each row has its own id and its own held link.
	pub(super) fn validate_bots(&self) -> Result<(), InvalidIntent> {
		let rows = self.bots.as_slice();
		for (at, row) in rows.iter().enumerate() {
			if rows[..at]
				.iter()
				.any(|prior| prior.id == row.id || prior.link == row.link)
			{
				return Err(InvalidIntent::Duplicate);
			}
		}
		Ok(())
	}
}
