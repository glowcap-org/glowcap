//! The session's ordered graph shape, independent of storage and transport.
use super::super::custody::{Coordinate, References, RetainedField};
use super::{CUSTODY, EFFECT, Error, MAX_PAGES, PROVENANCE, WORKSPACE, custody, effects, pages};
use alloc::vec::Vec;

/// A prepared payload and its separately held field count. Root is workspace
/// fragment zero. Subsequent fragments, custody pages and receipts follow.
#[derive(Clone, Copy)]
pub struct GraphPage<'a> {
	pub schema: u64,
	pub version: u32,
	pub payload: &'a [u8],
	pub field_count: usize,
}

/// A saved graph read without its provenance, the origins of sent lines and
/// bridges and the direct continuations. Those pages are the largest part of a
/// busy session, and few reads use them.
pub struct Reading<R: References> {
	pub intent: super::super::workspace::Intent,
	/// The revision read by the write that last changed `intent`.
	pub fence: super::Fence,
	pub custody: custody::Custody<R>,
	pub effects: custody::EffectReceipts<R>,
}
/// The parts of one graph, with its provenance still encoded.
struct Parts<'a, R: References> {
	reading: Reading<R>,
	provenance: Vec<&'a [u8]>,
}

/// Read everything but the provenance, whose place in the graph and field
/// counts are checked and whose payloads stay unparsed. `decode_graph` also checks the
/// provenance against custody and the space every sent line reserves. The open
/// and each write make those checks, so this serves only a session that is
/// open. A stopped store needs `decode_graph`.
pub fn decode_reading<R: References>(
	input: &[GraphPage<'_>],
	restore: impl FnMut(usize, Coordinate, usize) -> Result<RetainedField<R>, Error>,
) -> Result<Reading<R>, Error> {
	decode_parts(input, restore).map(|parts| parts.reading)
}
pub fn decode_graph<R: References, C>(
	binding: custody::ResourceBinding<C>,
	input: &[GraphPage<'_>],
	restore: impl FnMut(usize, Coordinate, usize) -> Result<RetainedField<R>, Error>,
) -> Result<super::super::workspace::Record<R, C>, Error> {
	let Parts {
		reading: Reading {
			intent,
			fence,
			custody,
			effects,
		},
		provenance,
	} = decode_parts(input, restore)?;
	let private = super::provenance::decode(&provenance)?;
	super::check_outgoing(&private.outgoing, &custody)?;
	super::provenance::check_bridges(&private.bridges, &custody)?;
	let record = super::super::workspace::Record {
		binding,
		intent,
		fence,
		custody,
		outgoing: private.outgoing,
		bridges: private.bridges,
		continuations: private.continuations,
		effects,
	};
	super::reservations::check_sizes(&record, input.iter().map(|page| (page.schema, page.payload.len())))?;
	Ok(record)
}
fn decode_parts<'a, R: References>(
	input: &[GraphPage<'a>],
	mut restore: impl FnMut(usize, Coordinate, usize) -> Result<RetainedField<R>, Error>,
) -> Result<Parts<'a, R>, Error> {
	super::check_budget(input.iter().map(|page| page.payload))?;
	if input.is_empty() || input.len() > MAX_PAGES {
		return Err(Error::Capacity);
	}
	for page in input {
		if page.version != u32::from(super::super::VERSION) {
			return Err(Error::Format);
		}
	}
	let workspace_len = group(input, 0, WORKSPACE.id)?;
	if input[..workspace_len].iter().any(|page| page.field_count != 0) {
		return Err(Error::Fields);
	}
	let payloads: Vec<_> = input[..workspace_len].iter().map(|page| page.payload).collect();
	let (intent, fence) = super::decode_workspace(&payloads)?;
	let mut at = workspace_len;
	let mut custody = custody::Custody::default();
	let custody_start = at;
	while input.get(at).is_some_and(|page| page.schema == CUSTODY.id) {
		if group(input, at, CUSTODY.id)? != 1 {
			return Err(Error::Format);
		}
		let page = input[at];
		super::restore_custody(
			&mut custody,
			page.payload,
			page.field_count,
			at == custody_start,
			|coordinate, index| restore(at, coordinate, index),
		)?;
		at += 1;
	}
	if at == custody_start {
		return Err(Error::Format);
	}
	let count = if input.get(at).is_some_and(|page| page.schema == PROVENANCE.id) {
		group(input, at, PROVENANCE.id)?
	} else {
		0
	};
	if input[at..at + count].iter().any(|page| page.field_count != 0) {
		return Err(Error::Fields);
	}
	let provenance = input[at..at + count].iter().map(|page| page.payload).collect();
	at += count;
	let mut receipts = Vec::new();
	while at < input.len() {
		if receipts.len() == custody::MAX_EFFECTS {
			return Err(Error::Capacity);
		}
		let count = group(input, at, EFFECT.id)?;
		if input[at + 1..at + count].iter().any(|page| page.field_count != 0) {
			return Err(Error::Fields);
		}
		let payloads: Vec<_> = input[at..at + count].iter().map(|page| page.payload).collect();
		let receipt = effects::restore(&payloads, input[at].field_count, |coordinate, index| {
			restore(at, coordinate, index)
		})?;
		if receipts
			.iter()
			.any(|prior: &custody::EffectReceipt<R>| prior.operation == receipt.operation)
		{
			return Err(Error::Format);
		}
		receipts.push(receipt);
		at += count;
	}
	intent.validate(&custody).map_err(|_| Error::Fields)?;
	Ok(Parts {
		reading: Reading {
			intent,
			fence,
			custody,
			effects: crate::fields::List::new(receipts).ok_or(Error::Capacity)?,
		},
		provenance,
	})
}

fn group(input: &[GraphPage<'_>], at: usize, schema: u64) -> Result<usize, Error> {
	let first = input.get(at).ok_or(Error::Format)?;
	let count = pages::fragment_count(schema, first.payload)?;
	let group = input
		.get(at..at.checked_add(count).ok_or(Error::Capacity)?)
		.ok_or(Error::Format)?;
	if group.iter().any(|page| page.schema != schema) {
		return Err(Error::Format);
	}
	// Individual codecs validate every fragment's ordering and full header.
	Ok(count)
}
