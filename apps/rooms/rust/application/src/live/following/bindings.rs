//! Bind a child selection and a control gesture to the accepted capabilities.
use super::{Ask, Attempt, Follow, FollowId, Following, Handles, Held, Phase, Refusal, Via, Wanted};
use crate::live::followed::Role;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub(super) struct ParentBinding {
	parent: Attempt,
	issued: u64,
}

/// Which capabilities the active attempt gave a displayed copy. Ordinary
/// text and output updates do not invalidate a gesture to an existing binding.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ControlStamp {
	attempt: Attempt,
	issued: u64,
}

/// The link set from a specific displayed parent copy.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ChildStamp {
	parent: Attempt,
	issued: u64,
}

impl ControlStamp {
	pub fn words(self) -> [u64; 3] {
		[self.attempt.id.0, self.attempt.serial, self.issued]
	}
	pub fn from_words([id, serial, issued]: [u64; 3]) -> Self {
		Self {
			attempt: Attempt {
				id: FollowId(id),
				serial,
			},
			issued,
		}
	}
}

impl ChildStamp {
	pub fn words(self) -> [u64; 3] {
		[self.parent.id.0, self.parent.serial, self.issued]
	}
	pub fn from_words([id, serial, issued]: [u64; 3]) -> Self {
		Self {
			parent: Attempt {
				id: FollowId(id),
				serial,
			},
			issued,
		}
	}
}

impl<H: Handles> Follow<H> {
	pub(super) fn confirmed(&self) -> bool {
		!matches!(self.phase, Phase::Following { confirmed: false, .. })
	}

	pub(super) fn children(&self) -> Option<ChildStamp> {
		(self.confirmed() && self.reading.copy().current()).then(|| ChildStamp {
			parent: self.attempt,
			issued: self.reading.child_issued(),
		})
	}

	pub(super) fn stamp(&self) -> Option<ControlStamp> {
		let current = matches!(self.phase, Phase::Following { confirmed: true, .. }) && self.reading.copy().current();
		current.then(|| ControlStamp {
			attempt: self.attempt,
			issued: self.reading.control_issued(),
		})
	}
}

impl<H: Handles> Following<H> {
	pub(super) fn parent_reference(
		&self,
		wanted: &Wanted,
		from: Option<ChildStamp>,
	) -> Result<Option<(ParentBinding, &H::Reference)>, Refusal> {
		let Some((parent, number)) = wanted.parent() else {
			return if from.is_none() { Ok(None) } else { Err(Refusal::Under) };
		};
		let from = from.ok_or(Refusal::Under)?;
		let follow = self
			.follows
			.get(&from.parent.id)
			.filter(|held| held.key.0 == parent && held.children() == Some(from))
			.ok_or(Refusal::Under)?;
		if follow.reading.copy().child_kind(number) != Some(wanted.reads_as()) {
			return Err(Refusal::Under);
		}
		let (issued, reference) = follow.reading.binding(number, Role::Child).ok_or(Refusal::Under)?;
		let parent = ParentBinding {
			parent: follow.attempt,
			issued,
		};
		Ok(Some((parent, reference)))
	}

	pub(super) fn asked(wanted: &Wanted, parent: Option<(ParentBinding, &H::Reference)>) -> Ask<H::Reference> {
		let via = match parent {
			Some((_, reference)) => Via::Reference(reference.clone()),
			None => Via::Link(wanted.link().into()),
		};
		Ask {
			via,
			depth: wanted.depth(),
		}
	}

	/// Resolve a gesture only through the control binding that its view read.
	pub fn control(&self, id: FollowId, stamp: ControlStamp, number: Held) -> Result<&H::Reference, Refusal> {
		let held = self.follows.get(&id).ok_or(Refusal::Follow)?;
		if held.stamp() != Some(stamp) {
			return Err(Refusal::Control);
		}
		held.reading
			.binding(number, Role::Control)
			.map(|(_, reference)| reference)
			.ok_or(Refusal::Control)
	}
}
