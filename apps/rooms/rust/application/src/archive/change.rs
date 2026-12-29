//! History invalidation carries scope, never a record or file authority. A
//! consumer subscribes before reading and repeats a read invalidated in flight.
use super::{ConversationKind, Record};
use crate::text::DocumentText;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Change {
	All,
	Conversation {
		kind: ConversationKind,
		directory: DocumentText,
		conversation: DocumentText,
	},
}
impl Change {
	pub fn of(record: &Record) -> Option<Self> {
		Some(Self::Conversation {
			kind: record.conversation_kind()?,
			directory: record.directory().clone(),
			conversation: record.conversation().clone(),
		})
	}
}
