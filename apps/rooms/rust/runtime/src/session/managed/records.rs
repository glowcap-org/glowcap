//! The runtime projects typed held fields into the application's record codec.
use glowcap::{
	Ref, Result,
	loam::{self, BoundResource, Call, GraphField, GraphPage, Invocation, PageSchema, ReferenceRequest},
};
use rooms_application::content::session::{custody, records, workspace};
use rooms_application::failure::FailureCode;

pub struct References;
pub struct Metadata;
/// Candidates distinguish newly held authority from an unchanged committed
/// occurrence. Only dispatch restores retained authority. Staging copies edges.
#[derive(Clone, PartialEq, Eq)]
pub enum Field {
	Held(Ref),
	Retained(Location),
}
impl Field {
	fn graph<'a>(&self, input: Invocation<'a>) -> Result<GraphField<'a>> {
		Ok(match self {
			Self::Held(reference) => GraphField::Held(reference.clone()),
			Self::Retained(location) => GraphField::Retained {
				page: location.retained(input, "invalid retained field page")?,
				index: location.field,
			},
		})
	}
	pub fn resolve(&self, call: &mut Call<'_>, input: Invocation<'_>) -> Result<Ref> {
		match self.graph(input)? {
			GraphField::Held(reference) => Ok(reference),
			GraphField::Retained { page, index } => call.page_reference(page, index),
		}
	}
}
/// A descriptive occurrence inside this prepared graph, never held authority.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Location {
	pub page: usize,
	pub field: usize,
}
impl Location {
	/// Ask the runtime to restore the reference held here for this turn.
	pub fn restore(self) -> Result<ReferenceRequest> {
		let page = self.graph_page()?;
		Ok(ReferenceRequest::RestorePage {
			page,
			field: self.field,
		})
	}
	/// The same request, with the address that reaches the reference again.
	pub fn restore_with_uri(self) -> Result<ReferenceRequest> {
		let page = self.graph_page()?;
		Ok(ReferenceRequest::RestorePageWithUri {
			page,
			field: self.field,
		})
	}
	/// The page of the call's graph that holds this occurrence, or the refusal
	/// that says `what`.
	pub fn retained<'a>(self, input: Invocation<'a>, what: &str) -> Result<loam::Page<'a>> {
		input
			.graph
			.and_then(|pages| pages.get(self.page.checked_sub(1)?))
			.ok_or_else(|| loam::refusal(what))
	}
	/// Its page within the prepared graph, whose pages follow the root's own.
	fn graph_page(self) -> Result<usize> {
		self.page
			.checked_sub(1)
			.ok_or_else(|| loam::refusal("invalid custody page"))
	}
}
macro_rules! roles {
	($($role:ident),*) => {
		impl custody::References for References { $(type $role = Field;)* }
		impl custody::References for Metadata { $(type $role = Location;)* }
		fn located(coordinate: custody::Coordinate, location: Location) -> custody::RetainedField<Metadata> {
			match coordinate.role { $(custody::Role::$role => custody::RetainedField::$role(custody::Held {
				key: coordinate.key.retag(), reference: location,
			}),)* }
		}
		pub fn reference<'a>(field: &custody::Retained<'a, References>) -> &'a Field {
			match field { $(custody::Retained::$role(held) => &held.reference,)* }
		}
		pub fn location(field: &custody::Retained<'_, Metadata>) -> Location {
			match field { $(custody::Retained::$role(held) => held.reference,)* }
		}
		pub fn restored(coordinate: custody::Coordinate, reference: Field) -> custody::RetainedField<References> {
			match coordinate.role { $(custody::Role::$role => custody::RetainedField::$role(custody::Held {
				key: coordinate.key.retag(), reference,
			}),)* }
		}
	};
}
roles!(
	SessionAccess,
	SessionControl,
	RoomAccess,
	DirectoryAccess,
	DirectAccess,
	DirectInbox,
	ArchiveAccess,
	Operator,
	Operations,
	IrcConnection,
	Offer,
	AcceptedAccess,
	RoomControl,
	ArchiveControl,
	CreationReceipt,
	PublicationLease,
	RoomSeat,
	RoomSubject,
	RoomInbox,
	RoomFiles,
	Line,
	DirectoryName,
	DirectoryInbox,
	SourceBlob,
	BotOperator
);

pub type Record = workspace::Record<References, BoundResource>;
/// A saved graph's descriptive parts, without its provenance.
pub type Reading = records::Reading<Metadata>;

/// Decode candidate locations without acquiring upstream capabilities. The
/// prepared graph owns exact committed edge custody until atomic replacement.
pub fn decode(input: Invocation<'_>) -> Result<Record> {
	decode_with(input, unreadable, |page, coordinate, field| {
		Ok(restored(coordinate, Field::Retained(Location { page, field })))
	})
}
/// Decode and validate bounded payloads without restoring capability fields.
/// Only selected occurrences are subsequently requested from shared hosting.
/// The walk covers at most MAX_PAGES and MAX_AUTHORITY_BYTES. Rust owns the
/// decoded intent and field-location spines through this callback. Loam owns
/// prepared page bytes. Neither decode nor its locations grant invocation.
pub fn metadata(input: Invocation<'_>) -> Result<Reading> {
	records::decode_reading(&graph(input)?, locate).map_err(unreadable)
}
/// The whole graph without its capability fields, with every check the open
/// makes. A stopped store has had no open in this build, so its removal check
/// reads this and refuses a store this build cannot read in full.
#[cfg(not(target_arch = "wasm32"))]
pub fn stopped(input: Invocation<'_>) -> Result<workspace::Record<Metadata, BoundResource>> {
	decode_with(input, unreadable, locate)
}
/// The provenance alone: where sent lines and bridges came from and the direct
/// continuations that stand. A read that needs it asks for it beside
/// `metadata`, so every other read leaves those pages unparsed.
pub fn provenance(input: Invocation<'_>) -> Result<records::Private> {
	let payloads: Vec<_> = input
		.graph
		.ok_or_else(|| loam::refusal("session graph is not prepared"))?
		.iter()
		.filter(|page| page.schema().id == records::PROVENANCE.id)
		.map(|page| page.payload())
		.collect();
	records::decode_provenance(&payloads).map_err(unreadable)
}
fn locate(
	page: usize,
	coordinate: custody::Coordinate,
	field: usize,
) -> core::result::Result<custody::RetainedField<Metadata>, records::Error> {
	Ok(located(coordinate, Location { page, field }))
}
/// The workspace intent alone, for a read that uses nothing else. It parses
/// the workspace pages and leaves custody, provenance, and receipts unread, so
/// it repeats none of the checks between them. The open and every write made
/// those checks before the pages were committed.
pub fn intent(input: Invocation<'_>) -> Result<workspace::Intent> {
	records::decode_workspace(&workspace_payloads(input)?)
		.map(|(intent, _)| intent)
		.map_err(unreadable)
}
/// The workspace's fragments in order: the root payload, then the graph pages
/// that continue it.
fn workspace_payloads(input: Invocation<'_>) -> Result<Vec<&[u8]>> {
	let pages = input
		.graph
		.ok_or_else(|| loam::refusal("session graph is not prepared"))?;
	Ok(core::iter::once(input.payload)
		.chain(
			pages
				.iter()
				.take_while(|page| page.schema().id == records::WORKSPACE.id)
				.map(|page| page.payload()),
		)
		.collect())
}
/// Decode the saved graph as the session opens. Only here is a body the
/// codec cannot parse refused as saved data in another stored form, because
/// only an open reads data an earlier version may have written. The open
/// that reaches this has already called `start_live` (`opening.rs`), which
/// proposes a new lifetime marker to the store's write lane, and the private
/// call carrying this decode drives that lane. A refused open can therefore
/// leave the new marker committed in place of the prior one. The marker
/// carries no capability, and nothing of the session's records changes.
pub fn opened(input: Invocation<'_>) -> Result<()> {
	decode_with(input, unreadable_at_open, locate).map(drop)
}
/// The root payload and every graph page, in saved order, as the codec reads
/// them.
fn graph(input: Invocation<'_>) -> Result<Vec<records::GraphPage<'_>>> {
	let pages = input
		.graph
		.ok_or_else(|| loam::refusal("session graph is not prepared"))?;
	Ok(core::iter::once(records::GraphPage {
		schema: records::WORKSPACE.id,
		version: records::WORKSPACE.version,
		payload: input.payload,
		field_count: input.field_count,
	})
	.chain(pages.iter().map(|page| records::GraphPage {
		schema: page.schema().id,
		version: page.schema().version,
		payload: page.payload(),
		field_count: page.field_count(),
	}))
	.collect())
}
fn decode_with<R: custody::References>(
	input: Invocation<'_>,
	refused: fn(records::Error) -> glowcap::Error,
	restore: impl FnMut(
		usize,
		custody::Coordinate,
		usize,
	) -> core::result::Result<custody::RetainedField<R>, records::Error>,
) -> Result<workspace::Record<R, BoundResource>> {
	records::decode_graph(
		custody::ResourceBinding {
			resource: input.bound_resource,
		},
		&graph(input)?,
		restore,
	)
	.map_err(refused)
}
/// A saved graph the codec refused as the session opens, as the refusal the
/// session answers with. Loam checked each record's checksum before the codec
/// read it, so a body the codec cannot parse was written whole in another
/// stored form.
fn unreadable_at_open(error: records::Error) -> glowcap::Error {
	match error {
		records::Error::Json(_) => loam::refusal(FailureCode::SessionStateUnreadable.line(OTHER_FORM)),
		error => unreadable(error),
	}
}
/// A saved graph the codec refused once the session is open. The open read
/// every body, so one that does not parse now was written by this run, and
/// the refusal says so without naming another stored form.
fn unreadable(error: records::Error) -> glowcap::Error {
	match error {
		records::Error::Json(_) => loam::refusal("a saved record this session wrote does not decode"),
		records::Error::Capacity | records::Error::Format | records::Error::Fields => {
			loam::refusal("invalid session graph")
		}
	}
}
/// The detail of a saved record in a stored form this codec does not read.
pub const OTHER_FORM: &str = "a saved record is in another stored form";

/// Where a page is already saved exactly, counting the root as 0. A page with
/// references is looked up where they are saved, so it stays when pages ahead
/// of it come or go. One without is the `nth` of its schema. Pages with
/// references hold unique keys, and the others each have their own `nth`, so
/// no two find the same row.
fn unchanged<'f>(
	saved: &[records::GraphPage<'_>],
	schema: records::Schema,
	nth: usize,
	payload: &[u8],
	fields: impl ExactSizeIterator<Item = &'f Field> + Clone,
) -> Option<usize> {
	let at = match fields.clone().next() {
		Some(Field::Retained(from)) => from.page,
		Some(Field::Held(_)) => return None,
		None => saved.iter().position(|page| page.schema == schema.id)? + nth,
	};
	let page = saved.get(at)?;
	let same = (page.schema, page.version, page.field_count) == (schema.id, schema.version, fields.len())
		&& page.payload == payload
		&& fields
			.enumerate()
			.all(|(field, held)| matches!(held, Field::Retained(from) if *from == Location { page: at, field }));
	same.then_some(at)
}

/// One page of a replacement, which keeps its saved row when it is unchanged.
enum Candidate<'a> {
	Keep(loam::Page<'a>),
	Write {
		schema: PageSchema,
		payload: &'a [u8],
		fields: Vec<GraphField<'a>>,
	},
}
impl<'a> Candidate<'a> {
	fn new<'f>(
		input: Invocation<'a>,
		saved: &[records::GraphPage<'_>],
		schema: records::Schema,
		nth: usize,
		payload: &'a [u8],
		fields: impl ExactSizeIterator<Item = &'f Field> + Clone,
	) -> Result<Self> {
		if let Some(page) =
			unchanged(saved, schema, nth, payload, fields.clone()).and_then(|at| input.graph?.get(at.checked_sub(1)?))
		{
			return Ok(Self::Keep(page));
		}
		Ok(Self::Write {
			schema: PageSchema {
				id: schema.id,
				version: schema.version,
			},
			payload,
			fields: fields.map(|field| field.graph(input)).collect::<Result<_>>()?,
		})
	}
	fn referenced(
		input: Invocation<'a>,
		saved: &[records::GraphPage<'_>],
		schema: records::Schema,
		nth: usize,
		page: &'a records::Page<'_, References>,
	) -> Result<Self> {
		Self::new(
			input,
			saved,
			schema,
			nth,
			&page.payload,
			page.fields.iter().map(reference),
		)
	}
	fn page(&self) -> GraphPage<'_> {
		match self {
			Self::Keep(page) => GraphPage::Keep(*page),
			Self::Write {
				schema,
				payload,
				fields,
			} => GraphPage::Write {
				schema: *schema,
				payload,
				fields,
			},
		}
	}
}

/// The codec owns page ordering and the intent fence, which advances only when
/// this write changes the intent. These temporary spines borrow its payloads
/// through one shared staging call. Only Loam's candidate survives the callback.
pub fn replace(call: &mut Call<'_>, input: Invocation<'_>, record: &mut Record) -> Result<()> {
	rooms_application::content::session::bridge::retire(record);
	rooms_application::content::session::outgoing::retire(record);
	let stored = workspace_payloads(input)?;
	let encoded = records::encode_replacement(record, &stored, input.content_revision)
		.map_err(|_| loam::refusal("session record exceeds its profile"))?;
	let saved = graph(input)?;
	let plain = |schema, nth, payload| Candidate::new(input, &saved, schema, nth, payload, core::iter::empty());
	let referenced = |schema, nth, page| Candidate::referenced(input, &saved, schema, nth, page);
	let pages: Vec<_> = (encoded.workspace.iter().enumerate().skip(1))
		.map(|(nth, payload)| plain(records::WORKSPACE, nth, payload))
		.chain((encoded.custody.iter().enumerate()).map(|(nth, page)| referenced(records::CUSTODY, nth, page)))
		.chain((encoded.provenance.iter().enumerate()).map(|(nth, payload)| plain(records::PROVENANCE, nth, payload)))
		.chain((encoded.effects.iter().flatten().enumerate()).map(|(nth, page)| referenced(records::EFFECT, nth, page)))
		.collect::<Result<_>>()?;
	let candidate: Vec<_> = pages.iter().map(Candidate::page).collect();
	call.replace_graph(&encoded.workspace[0], &candidate)
}

/// Receipt changes preserve every workspace and custody page. Re-encode only
/// the bounded receipt window. Shared staging keeps the untouched physical rows.
pub fn replace_effects(call: &mut Call<'_>, input: Invocation<'_>, record: &Record) -> Result<()> {
	let pages = input
		.graph
		.ok_or_else(|| loam::refusal("session graph is not prepared"))?;
	let saved = graph(input)?;
	// Loam numbers child pages from zero. The codec includes the root first.
	let children = &saved[1..];
	let kept_count = children
		.iter()
		.take_while(|page| page.schema != records::EFFECT.id)
		.count();
	let kept = &children[..kept_count];
	let effects: Vec<_> = record
		.effects
		.as_slice()
		.iter()
		.map(records::encode_effect)
		.collect::<core::result::Result<_, _>>()
		.map_err(|_| loam::refusal("effect receipt exceeds its profile"))?;
	let sequence_page = kept
		.iter()
		.position(|page| page.schema == records::CUSTODY.id)
		.ok_or_else(|| loam::refusal("custody sequence page is absent"))?;
	let sequence = records::advance_identity_sequence(kept[sequence_page].payload, record.custody.next_identity())
		.map_err(|_| loam::refusal("invalid custody line sequence"))?;
	let payloads = || {
		core::iter::once(input.payload)
			.chain(kept.iter().enumerate().map(|(at, page)| {
				if at == sequence_page {
					sequence.as_deref().unwrap_or(page.payload)
				} else {
					page.payload
				}
			}))
			.chain(effects.iter().flatten().map(|page| page.payload.as_slice()))
	};
	records::check_budget(payloads()).map_err(|_| loam::refusal("session record exceeds its profile"))?;
	records::check_reservations(record, payloads())
		.map_err(|_| loam::refusal("outgoing settlement exceeds available session capacity"))?;
	let written: Vec<_> = (effects.iter().flatten().enumerate())
		.map(|(nth, page)| Candidate::referenced(input, &saved, records::EFFECT, nth, page))
		.collect::<Result<_>>()?;
	let candidate: Vec<_> = pages
		.iter()
		.take(kept.len())
		.enumerate()
		.map(|(at, page)| match sequence.as_deref() {
			Some(payload) if at == sequence_page => GraphPage::Update { page, payload },
			_ => GraphPage::Keep(page),
		})
		.chain(written.iter().map(Candidate::page))
		.collect();
	call.replace_graph(input.payload, &candidate)
}

/// Rewrite the selected receipt with its retained original source and targets
/// and newly held result fields. Unrelated receipt and workspace pages stay put.
pub fn settle_effect(
	call: &mut Call<'_>,
	input: Invocation<'_>,
	record: &Record,
	receipt: &custody::EffectReceipt<References>,
) -> Result<()> {
	let pages = input
		.graph
		.ok_or_else(|| loam::refusal("session graph is not prepared"))?;
	let start_of = |receipt: &custody::EffectReceipt<References>| -> Result<usize> {
		let Field::Retained(location) = receipt.source.reference else {
			return Err(loam::refusal("settlement requires a saved source"));
		};
		location
			.page
			.checked_sub(1)
			.ok_or_else(|| loam::refusal("invalid receipt page"))
	};
	let start = start_of(receipt)?;
	let mut end = pages.len();
	for other in record.effects.as_slice() {
		let page = start_of(other)?;
		if page > start {
			end = page;
			break;
		}
	}
	let encoded = records::encode_effect(receipt).map_err(|_| loam::refusal("effect receipt exceeds its profile"))?;
	let fields: Vec<_> = encoded
		.iter()
		.flat_map(|page| &page.fields)
		.map(|field| reference(field).graph(input))
		.collect::<Result<_>>()?;
	let mut remaining = fields.as_slice();
	let candidate: Vec<_> = pages
		.iter()
		.take(start)
		.map(GraphPage::Keep)
		.chain(encoded.iter().map(|page| {
			let (fields, rest) = remaining.split_at(page.fields.len());
			remaining = rest;
			GraphPage::Write {
				schema: PageSchema {
					id: records::EFFECT.id,
					version: records::EFFECT.version,
				},
				payload: &page.payload,
				fields,
			}
		}))
		.chain(pages.iter().skip(end).map(GraphPage::Keep))
		.collect();
	call.replace_graph(input.payload, &candidate)
}

#[cfg(test)]
mod tests {
	use super::{Field, Location, OTHER_FORM, records, unchanged, unreadable, unreadable_at_open};
	use rooms_application::failure::{Failure, FailureCode};

	/// Only a body in another form, read as the session opens, names the
	/// code. A graph whose pages parse but do not fit together is a different
	/// cause, and so is a body that does not parse once the session is open.
	#[test]
	fn only_a_body_in_another_form_is_refused_as_unreadable_saved_data() {
		let other_form = || records::Error::Json(serde_json::from_str::<u8>("{}").unwrap_err());
		assert_eq!(
			unreadable_at_open(other_form()).message(),
			Some(FailureCode::SessionStateUnreadable.line(OTHER_FORM).as_str())
		);
		let refused = unreadable(other_form());
		assert_eq!(Failure::parse(refused.message().unwrap()), None, "{refused}");
		let others: [fn() -> records::Error; 3] = [
			|| records::Error::Capacity,
			|| records::Error::Format,
			|| records::Error::Fields,
		];
		for error in others {
			for refused in [unreadable(error()), unreadable_at_open(error())] {
				assert_eq!(Failure::parse(refused.message().unwrap()), None, "{refused}");
			}
		}
	}

	/// A receipt keeps its row when an older one ahead of it goes. A page is
	/// written again when its bytes, its references or their order change.
	#[test]
	fn a_page_keeps_its_row_only_when_nothing_on_it_changed() {
		let saved = [
			(records::WORKSPACE, &b"root"[..], 0),
			(records::CUSTODY, b"sequence", 0),
			(records::EFFECT, b"first", 1),
			(records::EFFECT, b"second", 2),
		]
		.map(|(schema, payload, field_count)| records::GraphPage {
			schema: schema.id,
			version: schema.version,
			payload,
			field_count,
		});
		let at = |page, field| Field::Retained(Location { page, field });
		let (source, target, other) = (at(3, 0), at(3, 1), at(2, 0));
		let receipt =
			|nth, payload, fields: &[&Field]| unchanged(&saved, records::EFFECT, nth, payload, fields.iter().copied());

		assert_eq!(receipt(1, b"second", &[&source, &target]), Some(3));
		assert_eq!(receipt(0, b"second", &[&source, &target]), Some(3));
		assert_eq!(receipt(1, b"edited", &[&source, &target]), None);
		assert_eq!(receipt(1, b"second", &[&target, &source]), None);
		assert_eq!(receipt(1, b"second", &[&source, &other]), None);
		assert_eq!(receipt(1, b"second", &[&source]), None);
		assert_eq!(receipt(1, b"second", &[]), None);

		let custody = |nth, payload| unchanged(&saved, records::CUSTODY, nth, payload, core::iter::empty());
		assert_eq!(custody(0, b"sequence"), Some(1));
		assert_eq!(custody(0, b"advanced"), None);
		assert_eq!(custody(1, b"sequence"), None);
	}
}
