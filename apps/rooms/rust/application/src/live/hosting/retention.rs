//! Admission and eviction for the resident object table. The process that
//! keeps the most pays for room.
use super::{Effects, Handles, Hosting, KEEP_MS, MAX_KEPT, MAX_RESIDENT, ObjectId, ProcessId, Refusal};
use alloc::collections::{BTreeMap, BTreeSet};

impl<H: Handles> Hosting<H> {
	pub(super) fn open_count(&self) -> usize {
		self.objects.values().filter(|entry| entry.closed_at.is_none()).count()
	}

	/// Pick a withdrawal before opening a new object. Its future parent
	/// must survive admission even when it has no open descendants yet.
	pub(super) fn room_to_open(&self, parent: Option<ObjectId>) -> Result<Option<ObjectId>, Refusal> {
		if self.objects.len() < MAX_RESIDENT {
			return Ok(None);
		}
		self.victim(&self.protected(parent), &BTreeSet::new())
			.map(Some)
			.ok_or(Refusal::Full)
	}

	pub(super) fn keep(&mut self, newest: Option<ObjectId>, out: &mut Effects<H>) {
		let protected = self.protected(None);
		let newest: BTreeSet<_> = newest.into_iter().flat_map(|id| self.ancestors(id)).collect();
		while self.evictable(&protected).count() > MAX_KEPT {
			let Some(id) = self.victim(&protected, &newest) else {
				break;
			};
			self.remove(id, out);
		}
	}

	/// What to withdraw for room: the oldest closed object of the process
	/// that keeps the most, so a process that keeps more than the others
	/// pays for its own room. Ties go to the one whose oldest is older.
	fn victim(&self, protected: &BTreeSet<ObjectId>, spared: &BTreeSet<ObjectId>) -> Option<ObjectId> {
		let mut kept: BTreeMap<ProcessId, (usize, (u64, ObjectId))> = BTreeMap::new();
		for (closed_at, id) in self.evictable(protected).filter(|(_, id)| !spared.contains(id)) {
			let Some(entry) = self.objects.get(&id) else {
				continue;
			};
			let held = kept.entry(entry.owner).or_insert((0, (closed_at, id)));
			held.0 += 1;
			held.1 = held.1.min((closed_at, id));
		}
		kept.into_values()
			.max_by_key(|(count, oldest)| (*count, core::cmp::Reverse(*oldest)))
			.map(|(_, (_, id))| id)
	}

	/// Withdraw each unneeded object closed for `KEEP_MS`, and refuse each
	/// call unsettled for `MAX_CALL_MS`.
	pub fn expire(&mut self, now: u64, out: &mut Effects<H>) {
		let protected = self.protected(None);
		while let Some((closed_at, id)) = self.evictable(&protected).min() {
			if now.saturating_sub(closed_at) < KEEP_MS {
				break;
			}
			self.remove(id, out);
		}
		for place in self.processes.values_mut() {
			place.calls.expire(now, &mut out.refused);
		}
	}

	/// When `expire` next has something to do.
	pub fn next_expiry(&self) -> Option<u64> {
		let closed = self.evictable(&self.protected(None)).min();
		let withdrawn = closed.map(|(closed_at, _)| closed_at.saturating_add(KEEP_MS));
		let called = self.processes.values().filter_map(|place| place.calls.due()).min();
		withdrawn.into_iter().chain(called).min()
	}

	fn protected(&self, extra: Option<ObjectId>) -> BTreeSet<ObjectId> {
		let open = self.objects.iter().filter(|(_, entry)| entry.closed_at.is_none());
		open.map(|(id, _)| *id)
			.chain(extra)
			.flat_map(|id| self.ancestors(id))
			.collect()
	}

	fn evictable<'a>(&'a self, protected: &'a BTreeSet<ObjectId>) -> impl Iterator<Item = (u64, ObjectId)> + 'a {
		self.objects
			.iter()
			.filter_map(|(id, entry)| (!protected.contains(id)).then_some((entry.closed_at?, *id)))
	}
}
