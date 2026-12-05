//! Live objects: state one session hosts and other sessions follow.
//!
//! A live object has one source, the only place its state changes, and any
//! number of copies. The source applies a change, counts it as a revision,
//! and sends each follower what its share shows of it. A copy applies what it
//! is sent and never edits itself. Nothing here opens a socket or reads a
//! clock: the caller passes values in and sends what comes out.
//!
//! A kind of live object is a type that implements `Live`. This module
//! knows no kind's meaning, and a kind knows nothing of who follows it.
use alloc::vec::Vec;
use serde::{Deserialize, Serialize, de::DeserializeOwned};

pub mod copy;
#[cfg(test)]
pub(crate) mod fixtures;
pub mod followed;
pub mod following;
pub mod hosted;
pub mod hosting;
pub mod kind;
#[cfg(test)]
pub(crate) mod laws;
pub mod plain;
pub mod share;
pub mod source;
pub mod terminal;
#[cfg(test)]
mod tests;
pub mod transcript;
pub mod wire;

pub use copy::{Copied, Retired};
pub use share::{Control, Controls, Depth, Detail, Follow, Held, Linked, Numbers, Share, ShownReference};
pub use source::{Crowded, Delivery, FollowerId, Source};
pub use wire::Sent;

/// The contract one kind of live object implements.
///
/// Three laws hold for every implementation, and `laws::hold` checks them.
/// Replay: a copy that takes a snapshot and every later step equals what its
/// follow shows of the source. Projection: showing a state and applying a
/// shown change equals applying the change and showing the result. Bounds: no
/// accepted change takes a state past what `Live::check` accepts, or passes
/// `Live::MAX_CHANGE_BYTES` itself.
///
/// The kind's types are also its encoding: a state and a change travel as
/// they serialize, and `laws::hold` reads back every send it makes.
pub trait Live: Clone + PartialEq + core::fmt::Debug + Serialize + DeserializeOwned {
	/// The word a link names this kind by.
	const KIND: &'static str;
	type Change: Clone + PartialEq + core::fmt::Debug + Serialize + DeserializeOwned;
	/// The most bytes one send of this kind takes, which a state within its
	/// bounds never passes. A reader holds no more of a send than this.
	const MAX_SENT_BYTES: usize;
	/// The most bytes one change of this kind takes as its process sends
	/// it, which a change within its bounds never passes. A session reads no
	/// more of a change than this.
	const MAX_CHANGE_BYTES: usize;
	type Refusal: core::fmt::Debug + core::fmt::Display;

	/// Whether this state is one the kind accepts: its shape and its bounds.
	/// A copy asks this of every snapshot, because a host is not trusted.
	fn check(&self) -> Result<(), Self::Refusal>;
	/// Check initial producer state, before any share can project it.
	fn check_source(&self) -> Result<(), Self::Refusal> {
		self.check()
	}
	/// Apply one change. A refusal leaves the state exactly as it was.
	fn apply(&mut self, change: Self::Change) -> Result<(), Self::Refusal>;
	/// The changes that make room for `change`, oldest content first, or the
	/// refusal `change` meets however much room there is. Applying them in
	/// order and then `change` succeeds.
	fn fit(&self, change: &Self::Change) -> Result<Vec<Self::Change>, Self::Refusal>;
	/// What `follow` shows of this state.
	fn shown(&self, follow: &Follow) -> Self;
	/// What `follow` shows of `change`, given the state it is about to apply
	/// to. It adds nothing when the follow shows none of it.
	fn shown_change(&self, change: &Self::Change, follow: &Follow, out: &mut Vec<Self::Change>);

	/// The change that closes this state because its producer went away
	/// without saying, or nothing when it is closed already.
	fn lost(&self) -> Option<Self::Change>;
	/// Whether this state takes no more work.
	fn closed(&self) -> bool {
		self.lost().is_none()
	}

	/// Add the number of each reference this state names.
	fn held(&self, out: &mut Numbers);
	/// The declared kind for a number that links another live object.
	fn child_kind(&self, _number: Held) -> Option<&crate::word::Word> {
		None
	}
	/// Locate a reference visible at whole depth, without copying the state.
	fn shown_reference(&self, _share: &Share, _number: Held) -> Option<ShownReference<'_>> {
		None
	}
	/// Whether a change can alter the set of visible bindings. Kinds may
	/// skip revalidation only when both the change and any retention it
	/// needs preserve those bindings.
	fn changes_references(_change: &Self::Change) -> bool {
		true
	}
	/// Add the number of each reference `change` names.
	fn change_held(change: &Self::Change, out: &mut Numbers);
}

/// A state whole, at the revision it was taken.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Snapshot<S> {
	pub revision: u64,
	pub state: S,
}

/// Changes in order, and the revision a copy holds once it has applied them.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Step<C> {
	pub revision: u64,
	pub changes: Vec<C>,
}
