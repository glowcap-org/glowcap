//! A copy of a live object of any kind, as the session that follows it
//! holds it.
//!
//! A follower keeps copies of many kinds in one table, so it reaches each
//! through its kind's encoding. A send arrives as pages of bytes with
//! references beside the last. The copy leaves as bytes, the way its kind
//! writes a state.
//!
//! A host is not trusted. A send its kind refuses retires the copy, and
//! nothing the send named is kept.
use super::{Copied, Held, Live, Numbers, Sent, hosted, kind::Kind, wire::Assembly, wire::Invalid};
use alloc::{boxed::Box, string::String, vec, vec::Vec};

#[cfg(test)]
mod tests;

/// Why a copy was retired.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Retired {
	/// The pages are not a send of the kind.
	Send(Invalid),
	/// The first send was not a snapshot.
	First,
	/// The kind refused what was sent, in its own words.
	Kind(String),
	/// Something came after the follow ended.
	Ended,
	/// What arrived is no message a follower takes, in the words of
	/// whoever read it.
	Message(String),
	/// The host names another kind than the line did.
	Named,
}
impl core::fmt::Display for Retired {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		match self {
			Self::Send(invalid) => invalid.fmt(f),
			Self::First => f.write_str("a live object's first send is a snapshot"),
			Self::Kind(line) | Self::Message(line) => f.write_str(line),
			Self::Ended => f.write_str("this follow has ended"),
			Self::Named => f.write_str("this live object is of another kind than its line says"),
		}
	}
}
impl core::error::Error for Retired {}
impl From<Retired> for String {
	fn from(retired: Retired) -> Self {
		alloc::format!("{retired}")
	}
}

/// One copy of a kind its follower does not name.
pub trait Followed {
	/// Take one page of a send and the count of references beside it. The
	/// last page answers the number each of those references is named by,
	/// in their order. A refusal leaves no copy.
	fn page(&mut self, page: &[u8], last: bool, beside: usize) -> Result<Option<Vec<Held>>, Retired>;
	/// The revision the copy is at, or none while there is no copy.
	fn revision(&self) -> Option<u64>;
	fn closed(&self) -> bool;
	/// Every number the copy names, each once, in rising order.
	fn named(&self) -> Vec<Held>;
	/// The copy's state as its kind writes one, or none while there is no
	/// copy.
	fn state(&self) -> Option<Vec<u8>>;
	/// Drop the pages gathered of a send that did not finish.
	fn drop_pages(&mut self);
	/// Drop the copy and the pages gathered of a send.
	fn retire(&mut self);
}

struct Copy<S: Live> {
	pages: Assembly<S>,
	copy: Option<Copied<S>>,
}

/// Begin a copy of one kind.
pub(super) fn read<S: Live + 'static>() -> Box<dyn Followed> {
	Box::new(Copy::<S> {
		pages: Assembly::default(),
		copy: None,
	})
}

impl<S: Live> Followed for Copy<S> {
	fn page(&mut self, page: &[u8], last: bool, beside: usize) -> Result<Option<Vec<Held>>, Retired> {
		let held = self.copy.take();
		// A reference is paired with its number by position, so a place
		// for each stands in for it here.
		let pushed = self.pages.push(page, last, vec![(); beside]);
		let Some(received) = pushed.map_err(Retired::Send)? else {
			self.copy = held;
			return Ok(None);
		};
		let copy = match (held, received.sent) {
			(Some(copy), sent) => copy.take(sent),
			(None, Sent::Snapshot(snapshot)) => Copied::new(snapshot),
			(None, Sent::Step(_)) => return Err(Retired::First),
		};
		self.copy = Some(copy.map_err(|retired| Retired::Kind(alloc::format!("{retired}")))?);
		Ok(Some(received.references.into_iter().map(|(held, ())| held).collect()))
	}
	fn revision(&self) -> Option<u64> {
		self.copy.as_ref().map(Copied::revision)
	}
	fn closed(&self) -> bool {
		self.copy.as_ref().is_some_and(|copy| copy.state().closed())
	}
	fn named(&self) -> Vec<Held> {
		let mut named = Numbers::default();
		if let Some(copy) = &self.copy {
			copy.state().held(&mut named);
		}
		named.all()
	}
	fn state(&self) -> Option<Vec<u8>> {
		// A copy holds what its source could send whole, so a kind that
		// keeps its bound always writes it.
		hosted::state(self.copy.as_ref()?.state()).ok()
	}
	fn drop_pages(&mut self) {
		self.pages = Assembly::default();
	}
	fn retire(&mut self) {
		self.drop_pages();
		self.copy = None;
	}
}

/// One message a host sends a follower's inbox.
pub enum Told<'a, R> {
	/// One page of a send, with the references beside it.
	Send { page: &'a [u8], last: bool, beside: Vec<R> },
	/// The follow is over, and why, in the line a refusal to follow is
	/// written as.
	Ended { why: &'a str },
}

/// What one message did to a reading.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Took<'a> {
	/// A page that was not its send's last.
	Page,
	/// A whole send, and the copy moved.
	Moved,
	/// The host ended the follow and says why. The copy stays as last sent.
	Ended(&'a str),
}

/// A copy and the references that came beside its sends. Whoever takes a
/// follower's messages hands each one here, and says when the follow has
/// stopped. Nothing here sends or waits.
pub struct Reading<R> {
	copy: Box<dyn Followed>,
	/// One reference for each number the copy names, as last sent.
	beside: Vec<(Held, R)>,
}

impl<R> Reading<R> {
	pub fn new(kind: &Kind) -> Self {
		Self {
			copy: kind.read(),
			beside: Vec::new(),
		}
	}
	/// Take what arrived at the inbox: a message, or why it is none. A
	/// refusal leaves no copy, and it is the line the inbox answers with.
	pub fn take<'a>(&mut self, told: Result<Told<'a, R>, impl Into<String>>) -> Result<Took<'a>, Retired> {
		match told {
			Ok(Told::Ended { why }) => {
				self.stop();
				Ok(Took::Ended(why))
			}
			Ok(Told::Send { page, last, beside }) => self.send(page, last, beside),
			Err(line) => {
				self.retire();
				Err(Retired::Message(line.into()))
			}
		}
	}
	/// Take one page of a send and the references beside it.
	fn send<'a>(&mut self, page: &[u8], last: bool, beside: Vec<R>) -> Result<Took<'a>, Retired> {
		let numbers = match self.copy.page(page, last, beside.len()) {
			Ok(Some(numbers)) => numbers,
			Ok(None) => return Ok(Took::Page),
			Err(retired) => {
				self.retire();
				return Err(retired);
			}
		};
		for (number, reference) in numbers.into_iter().zip(beside) {
			self.beside.retain(|(held, _)| *held != number);
			self.beside.push((number, reference));
		}
		// The copy says which references it still names. The rest are let go.
		let named = self.copy.named();
		self.beside.retain(|(held, _)| named.binary_search(held).is_ok());
		Ok(Took::Moved)
	}
	/// The sends stopped. The copy stays as last sent, and a send that did
	/// not finish is dropped, so the next send starts whole.
	pub(super) fn stop(&mut self) {
		self.copy.drop_pages();
	}
	/// Keep no copy and none of its references.
	pub(super) fn retire(&mut self) {
		self.copy.retire();
		self.beside.clear();
	}
	/// The copy as last sent. It holds nothing before the first snapshot
	/// and after a refused send.
	pub fn copy(&self) -> &dyn Followed {
		&*self.copy
	}
	/// The reference the copy names by this number.
	pub fn reference(&self, number: Held) -> Option<&R> {
		let found = self.beside.iter().find(|(held, _)| *held == number);
		found.map(|(_, reference)| reference)
	}
}
