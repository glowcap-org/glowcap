//! Callback-borrowed graph pages. Zig owns selection, capture and atomic staging.
use super::{Call, check, invalid};
use crate::{Argument, Ref, Result, sys::loam as ffi};

#[derive(Clone, Copy)]
pub struct PageSchema {
	pub id: u64,
	pub version: u32,
}
pub struct Graph {
	pub schemas: Vec<PageSchema>,
	/// Methods whose requirements need current canonical graph pages, for both
	/// direct invocation and later forwarding through a retained facade.
	pub requirement_verbs: Vec<String>,
	pub max_pages: usize,
	pub max_payload_bytes: usize,
	pub max_edges: usize,
}
impl Graph {
	/// Conservative graph contribution to `Limits.call_bytes` for one complete
	/// preparation and replacement. Each bound covers old and new populations:
	/// `pages` excludes the root, `payload_bytes` includes it, and `fields`
	/// excludes resource bindings and page links. Snapshot/candidate copies,
	/// C page projections, staged edges and physical block overhead are included.
	/// Add reference preparation, managed state, receipts, argument projections,
	/// held occurrences, application callbacks and replies separately. Store
	/// staging, Rust buffers and Host network state have independent owners.
	pub fn call_size_bound(pages: usize, payload_bytes: usize, fields: usize) -> Result<usize> {
		let mut bytes = 0;
		check(
			// SAFETY: `bytes` is a local out-parameter the callee writes; the other arguments are plain integers and no
			// handle is involved.
			unsafe { ffi::glowcap_loam_graph_call_size_bound(pages, payload_bytes, fields, &mut bytes) },
		)?;
		Ok(bytes)
	}
}

/// All borrows end at callback return. A page token cannot be persisted as a
/// durable identity, manufacture authority, or select a row outside this graph.
#[derive(Clone, Copy)]
pub struct Page<'a>(&'a ffi::GlowcapLoamPage);
impl<'a> Page<'a> {
	pub fn schema(self) -> PageSchema {
		PageSchema {
			id: self.0.schema,
			version: self.0.version,
		}
	}
	pub fn payload(self) -> &'a [u8] {
		if self.0.payload_len == 0 {
			&[]
		} else {
			// SAFETY: `self.0` borrows a `GlowcapLoamPage` the C side passed to the active callback, and `payload_len`
			// is nonzero here, so `payload` points to `payload_len` readable bytes the C side keeps live until that
			// callback returns, which the `'a` borrow does not outlast.
			unsafe { core::slice::from_raw_parts(self.0.payload, self.0.payload_len) }
		}
	}
	pub fn field_count(self) -> usize {
		self.0.field_count
	}
	pub(super) fn handle(self) -> *const ffi::GlowcapLoamPageHandle {
		self.0.handle
	}
}

#[derive(Clone, Copy)]
pub struct Pages<'a>(&'a [ffi::GlowcapLoamPage]);
impl<'a> Pages<'a> {
	pub(super) unsafe fn prepared(input: &'a ffi::GlowcapLoamInvocation) -> Result<Option<Self>> {
		match input.graph_prepared {
			0 => Ok(None),
			// SAFETY: `graph_prepared == 1` says the C side filled `input.pages` and `input.page_count` as a live array
			// of prepared pages for the callback that passed `input`, which the `'a` borrow does not outlast.
			1 => Ok(Some(unsafe { Self::from_raw(input.pages, input.page_count) })),
			_ => Err(invalid("unknown graph preparation state")),
		}
	}
	pub(super) unsafe fn from_raw(pages: *const ffi::GlowcapLoamPage, count: usize) -> Self {
		Self(if count == 0 {
			&[]
		} else {
			// SAFETY: the caller declares that `pages` points to `count` initialized `GlowcapLoamPage` values valid for
			// `'a`, and the zero-length case is taken in the arm above, where the pointer may be null.
			unsafe { core::slice::from_raw_parts(pages, count) }
		})
	}
	pub fn get(self, index: usize) -> Option<Page<'a>> {
		self.0.get(index).map(Page)
	}
	pub fn iter(self) -> impl ExactSizeIterator<Item = Page<'a>> {
		self.0.iter().map(Page)
	}
	pub fn len(self) -> usize {
		self.0.len()
	}
	pub fn is_empty(self) -> bool {
		self.0.is_empty()
	}
}

/// A retained field copies its exact saved edge without restoring the target.
/// Page tokens borrow the active preparation and exclude the resource binding.
pub enum GraphField<'a> {
	Held(Ref),
	Retained { page: Page<'a>, index: usize },
}
impl GraphField<'_> {
	fn to_sys(&self) -> Result<ffi::GlowcapLoamGraphField> {
		Ok(match self {
			Self::Held(reference) => ffi::GlowcapLoamGraphField {
				page: core::ptr::null(),
				index: 0,
				reference: reference.to_sys()?,
			},
			Self::Retained { page, index } => ffi::GlowcapLoamGraphField {
				page: page.handle(),
				index: *index,
				reference: crate::sys::GlowcapReference { id: 0 },
			},
		})
	}
}
pub enum GraphPage<'a> {
	Keep(Page<'a>),
	/// Preserve the exact page and committed fields without restoring targets.
	Update {
		page: Page<'a>,
		payload: &'a [u8],
	},
	Write {
		schema: PageSchema,
		payload: &'a [u8],
		fields: &'a [GraphField<'a>],
	},
}

impl<'a> GraphPage<'a> {
	fn fields(&self) -> &'a [GraphField<'a>] {
		match self {
			Self::Write { fields, .. } => fields,
			Self::Keep(_) | Self::Update { .. } => &[],
		}
	}
}

impl Call<'_> {
	/// Borrow the canonical foreign URI from an explicitly requested restored
	/// recipe. Local and live recipes return None. The borrow ends
	/// at callback return and does not authorize capability disclosure.
	pub fn page_saved_uri(&self, page: Page<'_>, field: usize) -> Result<Option<&str>> {
		let mut uri = core::ptr::null();
		let mut len = 0;
		check(
			// SAFETY: `self.raw` is the call handle the C side passed to the enclosing callback; `Call`'s lifetime ties
			// this borrow to that callback, which keeps the handle live until it returns; `page.handle()` is a token of
			// the active preparation, which the same callback keeps live; `uri` and `len` are local out-parameters the
			// callee writes.
			unsafe { ffi::glowcap_loam_call_page_saved_uri(self.raw, page.handle(), field, &mut uri, &mut len) },
		)?;
		if uri.is_null() {
			return Ok(None);
		}
		// SAFETY: `uri` is non-null (checked above) and the callee set `len` bytes of canonical URI text there, which
		// it keeps borrowed through the callback that `&self` ties this slice to.
		core::str::from_utf8(unsafe { core::slice::from_raw_parts(uri, len) })
			.map(Some)
			.map_err(|_| invalid("saved URI is not UTF-8"))
	}
	/// Exact authority borrows this retained call until settlement. It may be
	/// used as a candidate field. Returning it requires explicit disclosure.
	/// The Rust Ref allocates one occurrence shared by its clones.
	/// Shared Call custody owns the capability retain, with no Rust Host guard.
	pub fn page_reference(&mut self, page: Page<'_>, field: usize) -> Result<Ref> {
		// SAFETY: `GlowcapReference` is a plain C struct of integers and null pointers; all-zero is a valid value, and
		// the callee fills it before it is read.
		let mut reference = unsafe { core::mem::zeroed() };
		check(
			// SAFETY: `self.raw` is the call handle the C side passed to the enclosing callback; `Call`'s lifetime ties
			// this borrow to that callback, which keeps the handle live until it returns; `page.handle()` is a token of
			// the active preparation, which the same callback keeps live; `reference` is an out-parameter the callee
			// fills.
			unsafe { ffi::glowcap_loam_call_page_reference(self.raw, page.handle(), field, &mut reference) },
		)?;
		Ok(Ref::borrowed(&reference))
	}
	pub fn disclose_page(&mut self, page: Page<'_>, field: usize, dependent: bool) -> Result<Argument> {
		// SAFETY: `GlowcapArgument` is a plain C struct of integers, null pointers, and nested plain C structs;
		// all-zero is a valid value, and the callee fills it before it is read.
		let mut value = unsafe { core::mem::zeroed() };
		check(
			// SAFETY: `self.raw` is the call handle the C side passed to the enclosing callback; `Call`'s lifetime ties
			// this borrow to that callback, which keeps the handle live until it returns; `page.handle()` is a token of
			// the active preparation, which the same callback keeps live; `dependent` is passed as a plain integer and
			// `value` is an out-parameter the callee fills.
			unsafe {
				ffi::glowcap_loam_call_disclose_page(self.raw, page.handle(), field, u32::from(dependent), &mut value)
			},
		)?;
		// SAFETY: `value` was filled by the successful `glowcap_loam_call_disclose_page` call above, and the views it
		// borrows belong to the call whose handle `self.raw` stays live through the callback, past this statement.
		unsafe { crate::value::borrowed_argument(&value) }
	}
	/// Copies the foreign candidate once into Zig's bounded retained call.
	/// Temporary field and descriptor spines retire when this setter returns.
	/// They contain no transaction state or independent persistence authority.
	pub fn replace_graph(&mut self, payload: &[u8], pages: &[GraphPage<'_>]) -> Result<()> {
		with_replacements(pages, |candidates| {
			// SAFETY: the callback owns this call. The root payload and the page
			// and field arrays stay live until the copying setter returns.
			check(unsafe {
				ffi::glowcap_loam_call_replace_graph_copying(
					self.raw,
					payload.as_ptr(),
					payload.len(),
					candidates.as_ptr(),
					candidates.len(),
				)
			})
		})
	}
}

fn with_replacements(
	pages: &[GraphPage<'_>],
	apply: impl FnOnce(&[ffi::GlowcapLoamPageReplacement]) -> Result<()>,
) -> Result<()> {
	// Finish the backing array before lending any part of it to C. Pages
	// may share a source slice, so check the aggregate size independently.
	let count = pages
		.iter()
		.try_fold(0usize, |n, page| n.checked_add(page.fields().len()))
		.ok_or_else(|| invalid("too many graph fields"))?;
	let mut raw = crate::value::descriptor_buffer(count)?;
	for field in pages.iter().flat_map(GraphPage::fields) {
		raw.push(field.to_sys()?);
	}
	let mut candidates = crate::value::descriptor_buffer(pages.len())?;
	let mut remaining = raw.as_slice();
	for page in pages {
		candidates.push(match page {
			GraphPage::Keep(page) => ffi::GlowcapLoamPageReplacement {
				keep: page.handle(),
				schema: 0,
				version: 0,
				payload: core::ptr::null(),
				payload_len: 0,
				fields: core::ptr::null(),
				field_count: 0,
			},
			GraphPage::Update { page, payload } => ffi::GlowcapLoamPageReplacement {
				keep: page.handle(),
				schema: 0,
				version: 0,
				payload: payload.as_ptr(),
				payload_len: payload.len(),
				fields: core::ptr::null(),
				field_count: 0,
			},
			GraphPage::Write {
				schema,
				payload,
				fields,
			} => {
				let (fields, rest) = remaining.split_at(fields.len());
				remaining = rest;
				ffi::GlowcapLoamPageReplacement {
					keep: core::ptr::null(),
					schema: schema.id,
					version: schema.version,
					payload: payload.as_ptr(),
					payload_len: payload.len(),
					fields: fields.as_ptr(),
					field_count: fields.len(),
				}
			}
		});
	}
	apply(&candidates)
}

#[test]
fn replacement_fields_follow_their_pages() {
	let token = 0_u8;
	let original = ffi::GlowcapLoamPage {
		handle: core::ptr::from_ref(&token).cast(),
		schema: 7,
		version: 1,
		payload: core::ptr::null(),
		payload_len: 0,
		field_count: 2,
	};
	let page = Page(&original);
	let held = Ref::bare_id(42);
	let fields = [GraphField::Retained { page, index: 1 }, GraphField::Held(held.clone())];
	let write = |fields| GraphPage::Write {
		schema: page.schema(),
		payload: b"body",
		fields,
	};
	let pages = [
		write(&fields),
		GraphPage::Keep(page),
		write(&[]),
		GraphPage::Update { page, payload: b"new" },
		write(&fields[1..]),
	];
	with_replacements(&pages, |rows| {
		let [first, kept, empty, updated, last] = rows else {
			panic!("page count changed")
		};
		assert_eq!(kept.keep, original.handle);
		assert!(kept.payload.is_null());
		assert_eq!(updated.keep, original.handle);
		assert_eq!(updated.payload_len, 3);
		for row in [kept, empty, updated] {
			assert_eq!(row.field_count, 0);
		}
		assert_eq!((first.field_count, last.field_count), (2, 1));
		// SAFETY: the projection owns both field slices through this callback.
		let (pair, single) = unsafe { (core::slice::from_raw_parts(first.fields, 2), &*last.fields) };
		assert_eq!((pair[0].page, pair[0].index), (original.handle, 1));
		assert_eq!(pair[1].reference.id, 42);
		assert_eq!(last.fields, first.fields.wrapping_add(2));
		assert_eq!(single.reference.id, 42);
		Ok(())
	})
	.unwrap();

	held.begin_release().unwrap();
	assert!(with_replacements(&pages, |_| panic!("staged a released reference")).is_err());
}
