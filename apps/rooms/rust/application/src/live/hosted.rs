//! A live object of any kind, as the session that hosts it holds it.
//!
//! A host keeps objects of many kinds in one table, so it reaches each
//! through its kind's encoding. A state and a change arrive as bytes. A
//! send leaves as bytes, with the numbers of the references that travel
//! beside it and the followers it goes to.
use super::{Crowded, Follow, FollowerId, Held, Live, Sent, Share, ShownReference, Source};
use alloc::{boxed::Box, string::String, vec::Vec};
use serde::{Serialize, de::DeserializeOwned};

#[cfg(test)]
pub(in crate::live) mod tests;

/// Why a hosted object refuses.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Refused {
	/// The bytes are not a state or a change of the kind, or are past its
	/// bound.
	Value,
	/// The kind refused, in its own words.
	Kind(String),
	Crowded,
	/// The state does not fit one send. A kind that keeps its bound never
	/// answers this.
	Unsent,
}
impl core::fmt::Display for Refused {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		match self {
			Self::Value => f.write_str("the value is not one this kind of live object takes"),
			Self::Kind(line) => f.write_str(line),
			Self::Crowded => Crowded.fmt(f),
			Self::Unsent => f.write_str("this object's state does not fit one send"),
		}
	}
}
impl core::error::Error for Refused {}
impl From<Refused> for String {
	fn from(refused: Refused) -> Self {
		alloc::format!("{refused}")
	}
}

/// One send: its bytes, the numbers of the references that go beside its
/// last page in this order, and the followers it goes to.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Outgoing {
	pub bytes: Vec<u8>,
	pub revision: u64,
	pub held: Vec<Held>,
	pub to: Vec<FollowerId>,
}

/// What a host sends after a change or a settled send.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Sends {
	pub sends: Vec<Outgoing>,
	/// Followers let go because what they were owed did not fit one send.
	/// A kind that keeps its bound never drops one.
	pub dropped: Vec<FollowerId>,
}

/// One live object of a kind its host does not name.
pub trait Hosted {
	fn kind(&self) -> &'static str;
	fn revision(&self) -> u64;
	fn followers(&self) -> usize;
	/// Whether the object takes no more work.
	fn closed(&self) -> bool;
	/// The visible role and word of an issued number.
	fn reference(&self, shown: &Share, number: Held) -> Option<ShownReference<'_>>;
	/// Apply a change written in the kind's encoding. A refusal changes
	/// nothing and sends nothing.
	fn change(&mut self, change: &[u8], out: &mut Sends) -> Result<bool, Refused>;
	/// Close the object because its producer went away without saying. One
	/// that is closed stays as it is.
	fn lose(&mut self, out: &mut Sends) -> Result<bool, Refused>;
	/// Admit a follower and answer its first send.
	fn follow(&mut self, follow: Follow) -> Result<(FollowerId, Outgoing), Refused>;
	fn unfollow(&mut self, id: FollowerId) -> bool;
	/// One send to a follower settled.
	fn settled(&mut self, id: FollowerId, out: &mut Sends);
}

struct Object<S: Live>(Source<S>);

/// Read a value in a kind's encoding, refused past `most` bytes before it
/// is parsed.
fn read<T: DeserializeOwned>(bytes: &[u8], most: usize) -> Result<T, Refused> {
	if bytes.len() > most {
		return Err(Refused::Value);
	}
	serde_json::from_slice(bytes).map_err(|_| Refused::Value)
}

/// Write a value in a kind's encoding, as `read` takes it.
fn written<T: Serialize>(value: &T, most: usize) -> Result<Vec<u8>, Refused> {
	let bytes = serde_json::to_vec(value).map_err(|_| Refused::Value)?;
	if bytes.len() > most {
		return Err(Refused::Value);
	}
	Ok(bytes)
}
/// A state as its process opens an object from it.
pub fn state<S: Live>(state: &S) -> Result<Vec<u8>, Refused> {
	written(state, S::MAX_SENT_BYTES)
}
/// A change as its process sends it.
pub fn change<S: Live>(change: &S::Change) -> Result<Vec<u8>, Refused> {
	written(change, S::MAX_CHANGE_BYTES)
}
/// A change as a session reads it from its process.
pub fn read_change<S: Live>(bytes: &[u8]) -> Result<S::Change, Refused> {
	read(bytes, S::MAX_CHANGE_BYTES)
}

impl<S: Live> Object<S> {
	fn write(sent: &Sent<S>, to: Vec<FollowerId>) -> Result<Outgoing, Vec<FollowerId>> {
		match sent.encode() {
			Ok(bytes) => Ok(Outgoing {
				bytes,
				revision: sent.revision(),
				held: sent.held(),
				to,
			}),
			Err(_) => Err(to),
		}
	}
	fn send(&mut self, sent: &Sent<S>, to: Vec<FollowerId>, out: &mut Sends) {
		match Self::write(sent, to) {
			Ok(outgoing) => out.sends.push(outgoing),
			Err(to) => {
				for id in &to {
					self.0.unfollow(*id);
				}
				out.dropped.extend(to);
			}
		}
	}
	fn apply(&mut self, change: S::Change, out: &mut Sends) -> Result<bool, Refused> {
		let changes_references = S::changes_references(&change);
		let mut deliveries = Vec::new();
		let applied = self.0.change(change, &mut deliveries);
		for delivery in deliveries {
			self.send(&Sent::Step(delivery.step), delivery.to, out);
		}
		applied
			.map(|_| changes_references)
			.map_err(|refusal| Refused::Kind(alloc::format!("{refusal}")))
	}
}

impl<S: Live> Hosted for Object<S> {
	fn kind(&self) -> &'static str {
		S::KIND
	}
	fn revision(&self) -> u64 {
		self.0.revision()
	}
	fn followers(&self) -> usize {
		self.0.followers()
	}
	fn closed(&self) -> bool {
		self.0.state().closed()
	}
	fn reference(&self, shown: &Share, number: Held) -> Option<ShownReference<'_>> {
		self.0.state().shown_reference(shown, number)
	}
	fn change(&mut self, change: &[u8], out: &mut Sends) -> Result<bool, Refused> {
		let change = read_change::<S>(change)?;
		self.apply(change, out)
	}
	fn lose(&mut self, out: &mut Sends) -> Result<bool, Refused> {
		match self.0.state().lost() {
			Some(change) => self.apply(change, out),
			None => Ok(false),
		}
	}
	fn follow(&mut self, follow: Follow) -> Result<(FollowerId, Outgoing), Refused> {
		let (id, snapshot) = self.0.follow(follow).map_err(|Crowded| Refused::Crowded)?;
		Self::write(&Sent::Snapshot(snapshot), alloc::vec![id])
			.map(|outgoing| (id, outgoing))
			.map_err(|_| {
				self.0.unfollow(id);
				Refused::Unsent
			})
	}
	fn unfollow(&mut self, id: FollowerId) -> bool {
		self.0.unfollow(id)
	}
	fn settled(&mut self, id: FollowerId, out: &mut Sends) {
		if let Some(snapshot) = self.0.settled(id) {
			self.send(&Sent::Snapshot(snapshot), alloc::vec![id], out);
		}
	}
}

/// An object a host opened, or why it could not.
pub type Opened = Result<Box<dyn Hosted>, Refused>;

/// Open an object of one kind from a state in its encoding.
pub(super) fn open<S: Live + 'static>(state: &[u8]) -> Opened {
	let state = read::<S>(state, S::MAX_SENT_BYTES)?;
	let source = Source::new(state).map_err(|refusal| Refused::Kind(alloc::format!("{refusal}")))?;
	Ok(Box::new(Object(source)))
}
