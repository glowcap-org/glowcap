//! The exact target and issuance of a reference carried through a share.
use super::{Child, Entry, Handles, Hosting, MAX_REFERENCES, ObjectId, Reach, ShareId, Shared};
use crate::{
	live::{Held, ShownReference},
	word::Word,
};
use alloc::collections::BTreeMap;

pub(super) type Bindings<R> = BTreeMap<(ShareId, Held), Issued<R>>;

pub(super) struct Issued<R> {
	stamp: u64,
	target: Target,
	reference: R,
}

#[derive(PartialEq, Eq)]
pub(super) enum Target {
	Control(Word),
	Child(ObjectId),
	Absent,
}

#[derive(PartialEq, Eq)]
enum Offered<'a> {
	Control(&'a Word),
	Child(ObjectId),
	Absent,
}

impl Target {
	fn offered(&self) -> Offered<'_> {
		match self {
			Self::Control(word) => Offered::Control(word),
			Self::Child(child) => Offered::Child(*child),
			Self::Absent => Offered::Absent,
		}
	}
}

impl Offered<'_> {
	fn retain(self) -> Target {
		match self {
			Self::Control(word) => Target::Control(word.clone()),
			Self::Child(child) => Target::Child(child),
			Self::Absent => Target::Absent,
		}
	}
}

fn offered<'a, H: Handles>(
	objects: &'a BTreeMap<ObjectId, Entry>,
	children: &BTreeMap<(ObjectId, Held), Child>,
	shared: Option<&Shared<H>>,
	object: ObjectId,
	number: Held,
) -> Offered<'a> {
	let Some((entry, share)) = objects.get(&object).zip(shared) else {
		return Offered::Absent;
	};
	match entry.object.reference(&share.shown, number) {
		Some(ShownReference::Control(word)) => Offered::Control(word),
		Some(ShownReference::Child(kind)) => children
			.get(&(object, number))
			.map(Child::object)
			.filter(|id| {
				objects
					.get(id)
					.is_some_and(|entry| entry.object.kind() == kind.as_str())
			})
			.map_or(Offered::Absent, Offered::Child),
		None => Offered::Absent,
	}
}

impl<H: Handles> Hosting<H> {
	pub(super) fn bound(&self, reach: Reach) -> Option<&Target> {
		let held = self.references.get(&reach.object)?.get(&(reach.share, reach.held?))?;
		(Some(held.stamp) == reach.issuance).then_some(&held.target)
	}

	pub(super) fn issue(
		&mut self,
		share: ShareId,
		object: ObjectId,
		number: Held,
		revision: u64,
		mint: impl FnOnce(Reach) -> Option<H::Reference>,
	) -> Option<H::Reference> {
		let entry = self.objects.get(&object)?;
		let slot = (share, number);
		let held = self.references.get(&object);
		// Changes that move a binding retire its cache entry before sending.
		// Followers of the same share can reuse the issued reference without
		// looking through the kind's state again.
		let target = if entry.object.revision() != revision {
			// A stale send still needs an inert positional argument.
			Offered::Absent
		} else if let Some(issued) = held.and_then(|held| held.get(&slot)) {
			return Some(issued.reference.clone());
		} else {
			offered(&self.objects, &self.children, self.shares.get(&share), object, number)
		};
		if target != Offered::Absent {
			let count = held.map_or(0, |held| held.range((share, Held(0))..=(share, Held(u32::MAX))).count());
			if count >= MAX_REFERENCES {
				return None;
			}
		}
		let target = target.retain();
		let stamp = self.mint();
		let reach = Reach {
			share,
			object,
			held: Some(number),
			issuance: Some(stamp),
		};
		let reference = mint(reach)?;
		if target != Target::Absent {
			self.references.entry(object).or_default().insert(
				slot,
				Issued {
					stamp,
					target,
					reference: reference.clone(),
				},
			);
		}
		Some(reference)
	}

	/// Forget bindings that no longer name the target shown by their share.
	/// Calls already admitted to the process keep their outcomes.
	pub(super) fn revalidate(&mut self, object: ObjectId) {
		if let Some(bindings) = self.references.get_mut(&object) {
			let (objects, children, shares) = (&self.objects, &self.children, &self.shares);
			bindings.retain(|(share, number), held| {
				held.target.offered() == offered(objects, children, shares.get(share), object, *number)
			});
		}
	}

	#[cfg(test)]
	pub(super) fn reference_at(&self, share: ShareId, object: ObjectId, number: Held) -> Reach {
		let issuance = self
			.references
			.get(&object)
			.and_then(|held| held.get(&(share, number)))
			.map(|held| held.stamp);
		Reach {
			share,
			object,
			held: Some(number),
			issuance,
		}
	}

	pub(super) fn forget_targets(&mut self, gone: &[ObjectId]) {
		for bindings in self.references.values_mut() {
			bindings.retain(|_, held| !matches!(held.target, Target::Child(child) if gone.contains(&child)));
		}
	}

	pub(super) fn forget_bindings(&mut self, ended: impl Fn(ShareId, ObjectId) -> bool) {
		self.references.retain(|object, bindings| {
			bindings.retain(|(share, _), _| !ended(*share, *object));
			!bindings.is_empty()
		});
	}
}
