//! Private provenance follows the exact retained line, independently of receipts.
//! Exported workspace intent cannot supply or replace these recording origins.
use super::{custody, uploads, workspace};
use crate::{
	fields::{List, Text},
	open_graph::Selection,
	room::{act::Act, line::Standing, links::LineLinks, place::Place},
};
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct File {
	pub description: uploads::Description,
	pub source: custody::FieldKey<custody::SourceBlob>,
}

/// Captured in the admitted posting call and retained only with its private line.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Posting {
	#[serde(default, skip_serializing_if = "Option::is_none")]
	inbox: Option<custody::FieldKey<custody::DirectInbox>>,
	grant: crate::fields::Hex<33>,
}
impl Posting {
	pub fn new(inbox: Option<custody::FieldKey<custody::DirectInbox>>, grant: [u8; 33]) -> Self {
		Self {
			inbox,
			grant: crate::fields::Hex(grant),
		}
	}
	fn grant(&self) -> [u8; 33] {
		*self.grant.bytes()
	}
}
impl core::fmt::Debug for Posting {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		f.debug_struct("Posting").finish_non_exhaustive()
	}
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Origin {
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub posting: Option<Posting>,
	pub line: custody::FieldKey<custody::Line>,
	pub source: custody::FieldKey<custody::SessionAccess>,
	pub route: custody::FieldKey<custody::DirectAccess>,
	pub id: crate::session::state::SafeInteger,
	pub generation: Text<128, true>,
	pub directory: workspace::Id,
	pub conversation: workspace::Id,
	pub from: Text<32, true>,
	pub previews: Selection,
	#[serde(default, skip_serializing_if = "LineLinks::is_empty")]
	pub links: LineLinks,
	#[serde(default, skip_serializing_if = "core::ops::Not::not")]
	pub in_session: bool,
	/// What the line does, until it is edited.
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub act: Option<Act>,
	/// What the line has said, so its first words are recorded as said.
	#[serde(default, skip_serializing_if = "Standing::is_said")]
	pub standing: Standing,
	pub files: List<File, { crate::room::line::MAX_MESSAGE_FILES }>,
}

pub fn release_sources<R: custody::References, C>(record: &mut workspace::Record<R, C>, keys: &[custody::Coordinate]) {
	for key in keys {
		if record.intent.coordinates().any(|held| held == *key)
			|| record.outgoing.as_slice().iter().any(|origin| {
				(key.role == custody::Role::SessionAccess
					&& key.key.slot() == origin.source.slot()
					&& key.key.generation() == origin.source.generation())
					|| (key.role == custody::Role::SourceBlob
						&& origin.files.as_slice().iter().any(|file| {
							key.key.slot() == file.source.slot() && key.key.generation() == file.source.generation()
						}))
			})
			|| record.bridges.as_slice().iter().any(|witness| {
				(key.role == custody::Role::SessionAccess
					&& key.key.slot() == witness.source.slot()
					&& key.key.generation() == witness.source.generation())
					|| witness.access == Some(*key)
			}) {
			continue;
		}
		record.custody.remove(*key);
	}
}

/// Forgetting a line releases its private provenance in the same transaction.
/// Receipts retain their own source occurrences independently of this custody.
pub fn retire<R: custody::References, C>(record: &mut workspace::Record<R, C>) {
	let mut outgoing = core::mem::take(&mut record.outgoing);
	let retired = outgoing.partition_out(|origin| record.custody.line(origin.line).is_some());
	record.outgoing = outgoing;
	for origin in retired {
		let coordinate = |role, slot, generation| custody::Coordinate {
			role,
			key: custody::FieldKey::new(slot, generation),
		};
		let keys: alloc::vec::Vec<_> = core::iter::once(coordinate(
			custody::Role::SessionAccess,
			origin.source.slot(),
			origin.source.generation(),
		))
		.chain(
			origin
				.files
				.as_slice()
				.iter()
				.map(|file| coordinate(custody::Role::SourceBlob, file.source.slot(), file.source.generation())),
		)
		.collect();
		release_sources(record, &keys);
	}
}
impl Origin {
	/// Match the peer-supplied author number to the posting call captured on this exact route.
	pub fn posting_grant(
		&self,
		prompt: crate::room::message::LineId,
		conversation: &workspace::Id,
		route: super::records::continuation::Route,
	) -> Option<[u8; 33]> {
		let posting = self.posting.as_ref()?;
		(self.id.get() == prompt.get()
			&& &self.conversation == conversation
			&& self.route == route.access
			&& posting.inbox.is_none_or(|inbox| inbox == route.inbox))
		.then(|| posting.grant())
	}

	pub fn place(&self) -> Place {
		if self.in_session {
			Place::DirectSession
		} else {
			Place::Main
		}
	}

	pub fn validate<R: custody::References>(&self, held: &custody::Custody<R>) -> bool {
		crate::room::message::LineId::new(self.id.get()).is_some()
			&& held.line(self.line).is_some()
			&& held.session_access(self.source).is_some()
			&& self.from.text().as_str().is_some_and(crate::room::inbox::valid_nick)
			&& self
				.files
				.as_slice()
				.iter()
				.all(|file| held.source_blob(file.source).is_some() && file.description.file().is_ok())
	}
}

/// Only private settlement accepts this plan. Existing file coordinates select
/// retained custody. New files select exact source fields in the effect receipt.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Update {
	pub origin: Origin,
	pub existing: bool,
	pub files: List<FileSource, { crate::room::line::MAX_MESSAGE_FILES }>,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum FileSource {
	Retained(custody::FieldKey<custody::SourceBlob>),
	Submitted(usize),
}
impl Update {
	/// Compare the executor's completion with the admitted reservation. An
	/// explicit close can withdraw posting evidence while that effect runs.
	pub fn matches_completion(&self, completion: &mut Self) -> bool {
		if self.origin.posting.is_none() {
			completion.origin.posting = None;
		}
		completion == self
	}

	/// Future strong fields reserved before dispatch. Existing file sources
	/// retain their original occurrences and spend no additional field slots.
	pub fn reserved(&self) -> impl Iterator<Item = custody::Coordinate> + '_ {
		let coordinate = |role, slot, generation| custody::Coordinate {
			role,
			key: custody::FieldKey::new(slot, generation),
		};
		core::iter::once(coordinate(
			custody::Role::Line,
			self.origin.line.slot(),
			self.origin.line.generation(),
		))
		.chain(core::iter::once(coordinate(
			custody::Role::SessionAccess,
			self.origin.source.slot(),
			self.origin.source.generation(),
		)))
		.filter(|_| !self.existing)
		.chain(
			self.origin
				.files
				.as_slice()
				.iter()
				.zip(self.files.as_slice())
				.filter(|(_, selected)| matches!(selected, FileSource::Submitted(_)))
				.map(move |(file, _)| {
					coordinate(custody::Role::SourceBlob, file.source.slot(), file.source.generation())
				}),
		)
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use core::num::NonZeroU64;

	fn reservation() -> Update {
		fn key<K>(slot: u64) -> custody::FieldKey<K> {
			custody::FieldKey::new(NonZeroU64::new(slot).unwrap(), NonZeroU64::MIN)
		}
		Update {
			origin: Origin {
				posting: Some(Posting::new(Some(key(4)), [7; 33])),
				line: key(1),
				source: key(2),
				route: key(3),
				id: crate::session::state::SafeInteger::new(1).unwrap(),
				generation: Text::new("one".into()).unwrap(),
				directory: Text::new("directory".into()).unwrap(),
				conversation: Text::new("dm".into()).unwrap(),
				from: Text::new("asker".into()).unwrap(),
				previews: Selection::default(),
				links: LineLinks::default(),
				in_session: false,
				act: None,
				standing: Standing::Said,
				files: List::default(),
			},
			existing: false,
			files: List::default(),
		}
	}

	#[test]
	fn a_completion_after_close_settles_without_restore_of_posting_authority() {
		let original = reservation();
		let mut revoked = original.clone();
		revoked.origin.posting = None;
		let mut delivered = original.clone();

		assert!(revoked.matches_completion(&mut delivered));
		assert!(delivered.origin.posting.is_none());
		assert!(!original.matches_completion(&mut delivered));

		let mut unrelated = original;
		unrelated.origin.conversation = Text::new("another-dm".into()).unwrap();
		assert!(!revoked.matches_completion(&mut unrelated));
	}
}
