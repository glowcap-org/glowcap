//! Bounded record codecs for workspace intent, typed custody and effect receipts.
//! Capability bytes belong to shared hosting. These payloads contain only data
//! and coordinates paired with separately retained strong reference fields.
pub mod continuation;
mod effects;
mod graph;
mod pages;
mod provenance;
mod reservations;
use super::{
	custody::{self, Coordinate, Custody, References, Retained, RetainedField},
	workspace::Intent,
};
use alloc::vec::Vec;
pub use effects::{decode_effect, encode_effect};
pub use graph::{GraphPage, Reading, decode_graph, decode_reading};
pub use provenance::{Private, decode as decode_provenance};
pub use reservations::check_reservations;
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;

pub const PAGE_BYTES: usize = 48 * 1024;
pub const FIELDS_PER_PAGE: usize = 64;
pub const MAX_PAGES: usize = 64;
/// Register the complete family before opening storage. A payload page leaves
/// room for its envelope and bounded strong edges in the 64 KiB Store record.
#[derive(Clone, Copy)]
pub struct Schema {
	pub id: u64,
	pub version: u32,
	pub max_payload: usize,
	pub max_edges: usize,
}
pub const WORKSPACE: Schema = Schema {
	id: u64::from_be_bytes(*b"ROOMSW01"),
	version: super::VERSION as u32,
	max_payload: PAGE_BYTES,
	max_edges: MAX_PAGES + 1,
};
pub const CUSTODY: Schema = Schema {
	id: u64::from_be_bytes(*b"ROOMSC01"),
	version: super::VERSION as u32,
	max_payload: PAGE_BYTES,
	max_edges: FIELDS_PER_PAGE + 1,
};
pub const EFFECT: Schema = Schema {
	id: u64::from_be_bytes(*b"ROOMSE01"),
	version: super::VERSION as u32,
	max_payload: PAGE_BYTES,
	max_edges: custody::MAX_TARGET_FIELDS + custody::MAX_RESULT_FIELDS + 2,
};
pub const PROVENANCE: Schema = Schema {
	id: u64::from_be_bytes(*b"ROOMSP01"),
	version: super::VERSION as u32,
	max_payload: PAGE_BYTES,
	max_edges: 1,
};
pub const SCHEMAS: &[Schema] = &[WORKSPACE, CUSTODY, PROVENANCE, EFFECT];

/// The content revision read by the write that last changed a record's
/// intent. Loam advances the revision on every commit, so a gesture prepared
/// at a snapshot's revision saw that change exactly when the revision exceeds
/// it. Receipt and custody commits leave the intent alone and never make a
/// gesture stale.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Fence(u64);
impl Fence {
	/// Whether a gesture prepared at `base` saw the intent of the record now
	/// at `revision`. A base from the future is refused like a stale one.
	pub fn admits(self, base: u64, revision: u64) -> bool {
		base <= revision && base > self.0
	}
}

#[derive(Debug)]
pub enum Error {
	Capacity,
	Format,
	Fields,
	Json(serde_json::Error),
}
impl From<serde_json::Error> for Error {
	fn from(value: serde_json::Error) -> Self {
		Self::Json(value)
	}
}

pub struct Page<'a, R: References> {
	pub payload: Vec<u8>,
	/// Ordered fields borrow the original custody through shared save preparation.
	pub fields: Vec<Retained<'a, R>>,
}
/// Hosting restores exact strong fields before providing this input. The codec
/// checks role, slot, generation and count. It never looks up a publication.
pub struct RestoredPage<R: References> {
	pub payload: Vec<u8>,
	pub fields: Vec<RetainedField<R>>,
}

/// One complete candidate. The hosting owner stages these pages, their strong
/// fields and the resource binding in one transaction before publishing success.
pub struct Encoded<'a, R: References, C> {
	pub binding: &'a custody::ResourceBinding<C>,
	pub workspace: Vec<Vec<u8>>,
	pub custody: Vec<Page<'a, R>>,
	pub provenance: Vec<Vec<u8>>,
	pub effects: Vec<Vec<Page<'a, R>>>,
}
pub fn encode<R: References, C>(record: &super::workspace::Record<R, C>) -> Result<Encoded<'_, R, C>, Error> {
	encode_with(record, &serde_json::value::to_raw_value(&record.intent)?)
}
/// Encode `record` to replace the stored graph whose workspace pages are
/// `stored`, read at content `revision`. The fence advances only when the
/// intent's encoding changed. Encoding is deterministic, so an unchanged intent
/// keeps its bytes, and a changed encoding of an equal intent could only make
/// a gesture conflict early, never admit a stale one. The comparison costs one
/// reassembly of the stored pages beside the intent encoding `encode` makes.
pub fn encode_replacement<'a, R: References, C>(
	record: &'a mut super::workspace::Record<R, C>,
	stored: &[&[u8]],
	revision: u64,
) -> Result<Encoded<'a, R, C>, Error> {
	let bytes = pages::decode(WORKSPACE.id, stored)?;
	let previous: Workspace<'_> = serde_json::from_slice(&bytes)?;
	let intent = serde_json::value::to_raw_value(&record.intent)?;
	if previous.intent.get() != intent.get() {
		record.fence = Fence(revision);
	}
	encode_with(record, &intent)
}
fn encode_with<'a, R: References, C>(
	record: &'a super::workspace::Record<R, C>,
	intent: &RawValue,
) -> Result<Encoded<'a, R, C>, Error> {
	record.intent.validate(&record.custody).map_err(|_| Error::Fields)?;
	check_outgoing(&record.outgoing, &record.custody)?;
	provenance::check_bridges(&record.bridges, &record.custody)?;
	for (index, receipt) in record.effects.0.iter().enumerate() {
		if record.effects.0[..index]
			.iter()
			.any(|prior| prior.operation == receipt.operation)
		{
			return Err(Error::Format);
		}
	}
	let output = Encoded {
		binding: &record.binding,
		workspace: encode_raw_workspace(intent, record.fence)?,
		custody: encode_custody(&record.custody)?,
		provenance: provenance::encode(&record.outgoing, &record.bridges, &record.continuations)?,
		effects: record.effects.0.iter().map(encode_effect).collect::<Result<_, _>>()?,
	};
	check_budget(
		output
			.workspace
			.iter()
			.map(Vec::as_slice)
			.chain(output.custody.iter().map(|p| p.payload.as_slice()))
			.chain(output.provenance.iter().map(Vec::as_slice))
			.chain(output.effects.iter().flatten().map(|p| p.payload.as_slice())),
	)?;
	check_reservations(
		record,
		output
			.workspace
			.iter()
			.map(Vec::as_slice)
			.chain(output.custody.iter().map(|page| page.payload.as_slice()))
			.chain(output.provenance.iter().map(Vec::as_slice))
			.chain(output.effects.iter().flatten().map(|page| page.payload.as_slice())),
	)?;
	Ok(output)
}
pub fn decode<R: References, C>(
	binding: custody::ResourceBinding<C>,
	workspace: &[&[u8]],
	custody: Vec<RestoredPage<R>>,
	provenance: &[&[u8]],
	effects: Vec<Vec<RestoredPage<R>>>,
) -> Result<super::workspace::Record<R, C>, Error> {
	if effects.len() > custody::MAX_EFFECTS {
		return Err(Error::Capacity);
	}
	let sizes: Vec<_> = workspace
		.iter()
		.map(|page| (WORKSPACE.id, page.len()))
		.chain(custody.iter().map(|page| (CUSTODY.id, page.payload.len())))
		.chain(provenance.iter().map(|page| (PROVENANCE.id, page.len())))
		.chain(effects.iter().flatten().map(|page| (EFFECT.id, page.payload.len())))
		.collect();
	check_budget(
		workspace
			.iter()
			.copied()
			.chain(custody.iter().map(|p| p.payload.as_slice()))
			.chain(provenance.iter().copied())
			.chain(effects.iter().flatten().map(|p| p.payload.as_slice())),
	)?;
	let effects = effects.into_iter().map(decode_effect).collect::<Result<Vec<_>, _>>()?;
	for (index, receipt) in effects.iter().enumerate() {
		if effects[..index]
			.iter()
			.any(|prior| prior.operation == receipt.operation)
		{
			return Err(Error::Format);
		}
	}
	let private = self::provenance::decode(provenance)?;
	let (intent, fence) = decode_workspace(workspace)?;
	let record = super::workspace::Record {
		binding,
		intent,
		fence,
		custody: decode_custody(custody)?,
		outgoing: private.outgoing,
		bridges: private.bridges,
		continuations: private.continuations,
		effects: crate::fields::List::new(effects).ok_or(Error::Capacity)?,
	};
	record.intent.validate(&record.custody).map_err(|_| Error::Fields)?;
	check_outgoing(&record.outgoing, &record.custody)?;
	self::provenance::check_bridges(&record.bridges, &record.custody)?;
	reservations::check_sizes(&record, sizes)?;
	Ok(record)
}

type Origins = provenance::Origins;
pub(super) fn check_outgoing<R: References>(origins: &Origins, held: &Custody<R>) -> Result<(), Error> {
	for (at, origin) in origins.as_slice().iter().enumerate() {
		if !origin.validate(held) || origins.as_slice()[..at].iter().any(|other| other.line == origin.line) {
			return Err(Error::Fields);
		}
	}
	Ok(())
}

/// The workspace pages carry the intent beside its fence. The intent stays
/// borrowed raw text until it is decoded under its own bounds.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Workspace<'a> {
	fence: Fence,
	#[serde(borrow)]
	intent: &'a RawValue,
}
pub fn encode_workspace(intent: &Intent, fence: Fence) -> Result<Vec<Vec<u8>>, Error> {
	encode_raw_workspace(&serde_json::value::to_raw_value(intent)?, fence)
}
fn encode_raw_workspace(intent: &RawValue, fence: Fence) -> Result<Vec<Vec<u8>>, Error> {
	pages::encode(WORKSPACE.id, &serde_json::to_vec(&Workspace { fence, intent })?)
}
pub fn decode_workspace(payloads: &[&[u8]]) -> Result<(Intent, Fence), Error> {
	let bytes = pages::decode(WORKSPACE.id, payloads)?;
	let stored: Workspace<'_> = serde_json::from_slice(&bytes)?;
	let intent = Intent::decode(stored.intent.get()).map_err(|e| match e {
		super::workspace::DecodeError::Capacity => Error::Capacity,
		super::workspace::DecodeError::Json(e) => Error::Json(e),
	})?;
	Ok((intent, stored.fence))
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Fields {
	version: super::workspace::Version,
	next_identity: Option<crate::fields::SafeInteger>,
	coordinates: crate::fields::List<Coordinate, FIELDS_PER_PAGE>,
}

pub fn encode_custody<R: References>(custody: &Custody<R>) -> Result<Vec<Page<'_, R>>, Error> {
	let mut fields = custody.fields().peekable();
	let mut output = Vec::new();
	// The empty table still has a versioned payload.
	loop {
		let held: Vec<_> = fields.by_ref().take(FIELDS_PER_PAGE).collect();
		let coordinates = held.iter().map(Retained::coordinate).collect();
		let data = Fields {
			version: super::workspace::Version::V1,
			next_identity: output.is_empty().then(|| custody.next_identity()),
			coordinates: crate::fields::List::new(coordinates).ok_or(Error::Capacity)?,
		};
		let payloads = pages::encode(CUSTODY.id, &serde_json::to_vec(&data)?)?;
		if payloads.len() != 1 {
			return Err(Error::Capacity);
		}
		output.push(Page {
			payload: payloads.into_iter().next().ok_or(Error::Capacity)?,
			fields: held,
		});
		if fields.peek().is_none() {
			break;
		}
	}
	Ok(output)
}
pub fn decode_custody<R: References>(pages: Vec<RestoredPage<R>>) -> Result<Custody<R>, Error> {
	if pages.is_empty() || pages.len() > MAX_PAGES {
		return Err(Error::Capacity);
	}
	let mut custody = Custody::default();
	let mut bytes = 0usize;
	for (at, page) in pages.into_iter().enumerate() {
		bytes = bytes.checked_add(page.payload.len()).ok_or(Error::Capacity)?;
		if bytes > custody::MAX_AUTHORITY_BYTES {
			return Err(Error::Capacity);
		}
		let mut fields = page.fields.into_iter();
		restore_custody(&mut custody, &page.payload, fields.len(), at == 0, |_, _| {
			fields.next().ok_or(Error::Fields)
		})?;
	}
	Ok(custody)
}
/// Decode coordinates at their owner, then ask hosting for each exact field.
/// The resolver cannot turn payload bytes into authority or change its role.
fn restore_custody<R: References>(
	custody: &mut Custody<R>,
	payload: &[u8],
	field_count: usize,
	first: bool,
	mut restore: impl FnMut(Coordinate, usize) -> Result<RetainedField<R>, Error>,
) -> Result<(), Error> {
	let body = pages::decode(CUSTODY.id, &[payload])?;
	let data: Fields = serde_json::from_slice(&body)?;
	match (first, data.next_identity) {
		(true, Some(next)) => custody.set_next_identity(next),
		(false, None) => {}
		_ => return Err(Error::Format),
	}
	if data.coordinates.0.len() != field_count {
		return Err(Error::Fields);
	}
	for (index, coordinate) in data.coordinates.0.into_iter().enumerate() {
		let field = restore(coordinate, index)?;
		if field.borrowed().coordinate() != coordinate {
			return Err(Error::Fields);
		}
		custody.insert(field).map_err(|_| Error::Fields)?;
	}
	Ok(())
}

/// Only the first custody page owns the durable sender identity high water mark.
/// Advancing it preserves every strong field and the other physical pages.
pub fn advance_identity_sequence(payload: &[u8], next: crate::fields::SafeInteger) -> Result<Option<Vec<u8>>, Error> {
	let body = pages::decode(CUSTODY.id, &[payload])?;
	let mut data: Fields = serde_json::from_slice(&body)?;
	if data.next_identity == Some(next) {
		return Ok(None);
	}
	if data.next_identity.is_none() {
		return Err(Error::Format);
	}
	data.next_identity = Some(next);
	let mut encoded = pages::encode(CUSTODY.id, &serde_json::to_vec(&data)?)?;
	if encoded.len() != 1 {
		return Err(Error::Capacity);
	}
	Ok(encoded.pop())
}
/// The owning transaction includes all three families in this aggregate. A
/// bounded page is not a new per-record authority allowance.
pub fn check_budget<'a>(payloads: impl IntoIterator<Item = &'a [u8]>) -> Result<(), Error> {
	let mut count = 0;
	let mut bytes = 0usize;
	for payload in payloads {
		count += 1;
		bytes = bytes.checked_add(payload.len()).ok_or(Error::Capacity)?;
		if payload.len() > PAGE_BYTES || count > MAX_PAGES || bytes > custody::MAX_AUTHORITY_BYTES {
			return Err(Error::Capacity);
		}
	}
	Ok(())
}
