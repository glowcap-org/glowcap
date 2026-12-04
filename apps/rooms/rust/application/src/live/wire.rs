//! How a snapshot and a step travel from a source to a copy.
//!
//! A send is one value written as JSON, cut into pages of bounded bytes. The
//! references it names travel beside its last page, in the rising order of
//! their numbers, so a number in the value and a reference beside it are
//! paired by position and nothing else. The kind's types are the encoding's
//! one description: what a source writes is what a copy reads.
//!
//! A host is not trusted. A reader refuses a send past its kind's bound
//! before it holds the bytes, and a value that does not read retires one
//! copy.
use super::{Held, Live, Numbers, Snapshot, Step};
use alloc::vec::Vec;
use core::marker::PhantomData;
use serde::{Deserialize, Serialize};

#[cfg(test)]
mod tests;

/// The most bytes one page holds, the same as one call carries of a file.
pub const PAGE_BYTES: usize = crate::files::CHUNK_BYTES;

/// Why a send is refused.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Invalid {
	/// A page is empty, past its bound, or short before the last.
	Page,
	/// The send is past its kind's bound.
	Size,
	/// The bytes are not a snapshot or a step of this kind.
	Value,
	/// The references beside the send are not one for each number it names,
	/// or they came before its last page.
	References,
}
impl core::fmt::Display for Invalid {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		f.write_str(match self {
			Self::Page => "a page of a live object's send is not full before the last or is empty",
			Self::Size => "a live object's send is past its kind's bound",
			Self::Value => "a live object's send is not a snapshot or a step of its kind",
			Self::References => "a live object's send needs one reference for each it names, beside its last page",
		})
	}
}
impl core::error::Error for Invalid {}
impl From<Invalid> for alloc::string::String {
	fn from(invalid: Invalid) -> Self {
		alloc::format!("{invalid}")
	}
}

/// What a source sends a follower.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", bound = "")]
pub enum Sent<S: Live> {
	Snapshot(Snapshot<S>),
	Step(Step<S::Change>),
}

impl<S: Live> Sent<S> {
	pub(super) fn revision(&self) -> u64 {
		match self {
			Self::Snapshot(snapshot) => snapshot.revision,
			Self::Step(step) => step.revision,
		}
	}

	/// The numbers this send names, each once, in rising order. Its
	/// references travel beside it in this order.
	pub fn held(&self) -> Vec<Held> {
		let mut named = Numbers::default();
		match self {
			Self::Snapshot(snapshot) => snapshot.state.held(&mut named),
			Self::Step(step) => step
				.changes
				.iter()
				.for_each(|change| S::change_held(change, &mut named)),
		}
		named.all()
	}

	/// The bytes this send travels as. A source that kept its kind's bounds
	/// is never refused here.
	pub fn encode(&self) -> Result<Vec<u8>, Invalid> {
		// Writing fails only for a value JSON has no form for, and a kind's
		// types have one.
		let bytes = serde_json::to_vec(self).map_err(|_| Invalid::Value)?;
		if bytes.len() > S::MAX_SENT_BYTES {
			return Err(Invalid::Size);
		}
		Ok(bytes)
	}

	fn decode<R>(bytes: &[u8], references: Vec<R>) -> Result<Received<S, R>, Invalid> {
		let sent: Self = serde_json::from_slice(bytes).map_err(|_| Invalid::Value)?;
		let held = sent.held();
		if held.len() != references.len() {
			return Err(Invalid::References);
		}
		Ok(Received {
			sent,
			references: held.into_iter().zip(references).collect(),
		})
	}
}

/// One send as a copy's holder reads it: the value, and each reference
/// beside it under the number the value names it by.
#[derive(Debug, PartialEq)]
pub struct Received<S: Live, R> {
	pub sent: Sent<S>,
	pub references: Vec<(Held, R)>,
}

/// The pages of encoded bytes, each with whether it is the last.
pub fn pages(bytes: &[u8]) -> impl ExactSizeIterator<Item = (&[u8], bool)> {
	let count = bytes.len().div_ceil(PAGE_BYTES);
	bytes
		.chunks(PAGE_BYTES)
		.enumerate()
		.map(move |(at, page)| (page, at + 1 == count))
}

/// The pages of one kind's sends, gathered as they arrive.
#[derive(Debug)]
pub struct Assembly<S> {
	bytes: Vec<u8>,
	kind: PhantomData<fn() -> S>,
}
impl<S> Default for Assembly<S> {
	fn default() -> Self {
		Self {
			bytes: Vec::new(),
			kind: PhantomData,
		}
	}
}

impl<S: Live> Assembly<S> {
	/// Take the next page and the references that came beside it. The last
	/// page answers the whole send and leaves room for the next. A refusal
	/// drops the pages gathered so far.
	///
	/// A send of one page is read where it lies. A longer one is copied
	/// once, a page at a time, and never past the kind's bound.
	pub fn push<R>(&mut self, page: &[u8], last: bool, references: Vec<R>) -> Result<Option<Received<S, R>>, Invalid> {
		let gathered = core::mem::take(&mut self.bytes);
		let shaped = match last {
			true => !page.is_empty() && page.len() <= PAGE_BYTES,
			false => page.len() == PAGE_BYTES,
		};
		if !shaped {
			return Err(Invalid::Page);
		}
		if gathered.len() + page.len() > S::MAX_SENT_BYTES {
			return Err(Invalid::Size);
		}
		if !last && !references.is_empty() {
			return Err(Invalid::References);
		}
		if last && gathered.is_empty() {
			return Sent::decode(page, references).map(Some);
		}
		self.bytes = gathered;
		self.bytes.extend_from_slice(page);
		if !last {
			return Ok(None);
		}
		Sent::decode(&core::mem::take(&mut self.bytes), references).map(Some)
	}
	/// The bytes gathered of a send whose last page has not come.
	pub fn gathered(&self) -> usize {
		self.bytes.len()
	}
}
