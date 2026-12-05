//! One standing publication per share. Each holds at most one waiting answer.
//! A replacement has its own observation even when the public name is reused.
use super::{Effects, Handles, Hosting, ObjectId, ProcessId, Refusal, ShareId};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ShareLifetime {
	share: ShareId,
	number: u64,
}

pub(super) struct Observation<A> {
	number: u64,
	waiting: Option<A>,
}

impl<H: Handles> Hosting<H> {
	/// Issue the owner a fresh private observation. If issuing it fails, the
	/// previous observer stays attached. An object already closed never
	/// admits a new publication, even while its last state is still readable.
	pub fn share_lifetime<T, E>(
		&mut self,
		process: ProcessId,
		share: ShareId,
		issue: impl FnOnce(ShareLifetime) -> Result<T, E>,
		out: &mut Effects<H>,
	) -> Result<Result<T, E>, Refusal> {
		let object = self.shares.get(&share).ok_or(Refusal::Share)?.object;
		if self.owned(process, object)?.closed_at.is_some() {
			return Err(Refusal::Gone);
		}
		let number = self.mint();
		let held = self.shares.get_mut(&share).ok_or(Refusal::Share)?;
		Ok(issue(ShareLifetime { share, number }).inspect(|_| {
			let old = held.lifetime.replace(Observation { number, waiting: None });
			out.ended.extend(old.and_then(|old| old.waiting));
		}))
	}

	/// Whether `lifetime` is its share's current observation. One that is
	/// not never is again.
	pub fn observes(&self, lifetime: ShareLifetime) -> bool {
		let held = self.shares.get(&lifetime.share).and_then(|held| held.lifetime.as_ref());
		held.is_some_and(|held| held.number == lifetime.number)
	}

	/// Keep the latest wait for this observation. Its recipient can replace
	/// a wait it canceled locally. A retired observation settles immediately.
	pub fn observe_lifetime(&mut self, lifetime: ShareLifetime, answer: H::Answer, out: &mut Effects<H>) {
		let observation = self
			.shares
			.get_mut(&lifetime.share)
			.and_then(|held| held.lifetime.as_mut());
		match observation.filter(|held| held.number == lifetime.number) {
			Some(held) => out.ended.extend(held.waiting.replace(answer)),
			None => out.ended.push(answer),
		}
	}

	pub(super) fn end_lifetimes(&mut self, object: ObjectId, out: &mut Effects<H>) {
		let shares = self.shares.values_mut().filter(|shared| shared.object == object);
		out.ended
			.extend(shares.filter_map(|held| held.lifetime.take()?.waiting));
	}

	pub(super) fn remove_share(&mut self, share: ShareId, out: &mut Effects<H>) -> Option<H::Link> {
		let held = self.shares.remove(&share)?;
		out.ended.extend(held.lifetime.and_then(|old| old.waiting));
		Some(held.link)
	}
}
