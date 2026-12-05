//! The calls to a process's controls that it has yet to settle.
//!
//! A call waits until its process takes it, and stays unsettled until the
//! process answers it or what it was made through ends. Waiting and taken
//! calls count against one bound, so a process that settles nothing soon
//! has every further call refused.
use super::{CallId, ObjectId, Refusal, ShareId};
use crate::{live::Held, word::Word};
use alloc::{collections::BTreeMap, vec::Vec};

/// The most calls one process holds unsettled.
pub const MAX_CALLS: usize = 32;
/// The most bytes a call carries beside its verb.
pub const MAX_CALL_BYTES: usize = 4096;

/// One call to a control, as its process takes it. The share is the one the
/// caller's reference came through, so the process knows which control words
/// the caller was shown.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Call {
	pub id: CallId,
	pub share: ShareId,
	pub object: ObjectId,
	pub control: Held,
	pub verb: Word,
	/// What the verb takes, in the kind's encoding.
	pub body: Vec<u8>,
}

impl Call {
	/// Whether a call or its answer of this many bytes is within the bound.
	pub fn fits(bytes: usize) -> Result<(), Refusal> {
		if bytes > MAX_CALL_BYTES {
			return Err(Refusal::Size);
		}
		Ok(())
	}
}

/// An unsettled call and where its outcome goes.
enum Unsettled<A> {
	Waiting(Call, A),
	/// Taken by the process. What it was on is kept to refuse it by.
	Taken(ShareId, ObjectId, A),
}
impl<A> Unsettled<A> {
	fn on(&self) -> (ShareId, ObjectId) {
		match self {
			Self::Waiting(call, _) => (call.share, call.object),
			Self::Taken(share, object, _) => (*share, *object),
		}
	}
	fn answer(self) -> A {
		match self {
			Self::Waiting(_, answer) | Self::Taken(_, _, answer) => answer,
		}
	}
}

/// A process's unsettled calls. Identities rise, so the oldest is first.
pub(super) struct Calls<A>(BTreeMap<CallId, Unsettled<A>>);
impl<A> Default for Calls<A> {
	fn default() -> Self {
		Self(BTreeMap::new())
	}
}

impl<A> Calls<A> {
	pub fn full(&self) -> bool {
		self.0.len() == MAX_CALLS
	}
	pub fn push(&mut self, call: Call, answer: A) {
		self.0.insert(call.id, Unsettled::Waiting(call, answer));
	}
	/// Hand over at most `most` waiting calls, the oldest first.
	pub fn take(&mut self, most: usize) -> Vec<Call> {
		let waiting = self
			.0
			.iter()
			.filter(|(_, unsettled)| matches!(unsettled, Unsettled::Waiting(..)));
		let ids: Vec<CallId> = waiting.take(most).map(|(id, _)| *id).collect();
		let mut taken = Vec::with_capacity(ids.len());
		for id in ids {
			if let Some(Unsettled::Waiting(call, answer)) = self.0.remove(&id) {
				self.0.insert(id, Unsettled::Taken(call.share, call.object, answer));
				taken.push(call);
			}
		}
		taken
	}
	/// Forget a call, taken or still waiting, and hand back where its
	/// outcome goes.
	pub fn settle(&mut self, id: CallId) -> Option<A> {
		self.0.remove(&id).map(Unsettled::answer)
	}
	/// Refuse every unsettled call `ended` picks by its share and object.
	pub fn refuse(&mut self, ended: impl Fn(ShareId, ObjectId) -> bool, why: &Refusal, out: &mut Vec<(A, Refusal)>) {
		let picked = self.0.iter().filter(|(_, unsettled)| {
			let (share, object) = unsettled.on();
			ended(share, object)
		});
		let ids: Vec<CallId> = picked.map(|(id, _)| *id).collect();
		for id in ids {
			if let Some(unsettled) = self.0.remove(&id) {
				out.push((unsettled.answer(), why.clone()));
			}
		}
	}
}
