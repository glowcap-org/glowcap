//! One number names one role and kind within a transcript revision.
use super::{Body, Change, Content, EntryId, Refusal, Transcript};
use crate::live::{Control, Detail, Held, Linked, Share, ShownReference};
use alloc::collections::BTreeMap;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Position {
	Stop,
	Within,
	Entry(EntryId),
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Reference<'a> {
	Control(&'a Control),
	Linked(&'a Linked),
}

impl<'a> Reference<'a> {
	fn named_by(self) -> Held {
		match self {
			Self::Control(control) => control.reference,
			Self::Linked(link) => link.reference,
		}
	}

	fn in_body(body: &'a Body) -> Option<Self> {
		match body {
			Body::Child(link) => Some(Self::Linked(link)),
			Body::Request(request) => request.control.as_ref().map(Self::Control),
			_ => None,
		}
	}

	fn in_content(content: &'a Content) -> Option<Self> {
		match content {
			Content::Body(body) => Self::in_body(body),
			Content::Trimmed | Content::Withheld => None,
		}
	}
}

impl Transcript {
	fn references(&self) -> impl Iterator<Item = (Position, Reference<'_>)> {
		self.head
			.stop
			.iter()
			.map(|stop| (Position::Stop, Reference::Control(stop)))
			.chain(
				self.head
					.within
					.iter()
					.map(|link| (Position::Within, Reference::Linked(link))),
			)
			.chain(self.entries.iter().filter_map(|entry| {
				Reference::in_content(&entry.content).map(|reference| (Position::Entry(entry.id), reference))
			}))
	}

	pub(super) fn child_kind(&self, number: Held) -> Option<&crate::word::Word> {
		self.references().find_map(|(_, reference)| match reference {
			Reference::Linked(link) if link.reference == number => Some(&link.kind),
			_ => None,
		})
	}

	pub(super) fn shown_reference(&self, share: &Share, number: Held) -> Option<ShownReference<'_>> {
		self.references().find_map(|(at, reference)| {
			if reference.named_by() != number {
				return None;
			}
			match reference {
				Reference::Linked(link) => Some(ShownReference::Child(&link.kind)),
				Reference::Control(control) => {
					let included = match at {
						Position::Entry(id) if share.detail == Detail::Outline => {
							self.entry(id).is_some_and(|entry| entry.outlined)
						}
						_ => true,
					};
					(included && share.controls.includes(&control.word))
						.then_some(ShownReference::Control(&control.word))
				}
			}
		})
	}

	pub(super) fn check_references(&self) -> Result<(), Refusal> {
		let mut named = BTreeMap::new();
		for (_, reference) in self.references() {
			if named
				.insert(reference.named_by(), reference)
				.is_some_and(|held| held != reference)
			{
				return Err(Refusal::Reference);
			}
		}
		Ok(())
	}

	/// Only changes that introduce a reference need to inspect the others.
	/// The incoming reference replaces whatever occupied the same field.
	pub(super) fn check_reference_change(&self, change: &Change) -> Result<(), Refusal> {
		let (position, added) = match change {
			Change::Stop(Some(control)) => (Position::Stop, Some(Reference::Control(control))),
			Change::Within(Some(link)) => (Position::Within, Some(Reference::Linked(link))),
			Change::Open(entry) => (Position::Entry(entry.id), Reference::in_content(&entry.content)),
			Change::Rewrite { id, body } => (Position::Entry(*id), Reference::in_body(body)),
			_ => return Ok(()),
		};
		let Some(added) = added else {
			return Ok(());
		};
		if self
			.references()
			.any(|(at, held)| at != position && held.named_by() == added.named_by() && held != added)
		{
			return Err(Refusal::Reference);
		}
		Ok(())
	}
}
