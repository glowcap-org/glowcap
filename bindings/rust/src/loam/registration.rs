//! Stable registration projection. Zig copies declaration data during attach.
//! Rust callback addresses remain fixed until the attachment retires.
use super::{Graph, Method, Registration, Retry, content};
use crate::{context::ContextInner, sys::loam as ffi};
use std::rc::Rc;

/// The wire tables borrow verb strings from the registration. The graph
/// descriptor lives in the row itself, so finish the rows before lending it.
struct Row {
	schema: u64,
	version: u32,
	_names: Vec<Method>,
	methods: Vec<ffi::GlowcapLoamMethod>,
	graph: Option<GraphRow>,
}

struct GraphRow {
	_names: Vec<String>,
	_schemas: Vec<ffi::GlowcapLoamGraphSchema>,
	_verbs: Vec<ffi::GlowcapLoamGraphVerb>,
	view: ffi::GlowcapLoamGraph,
}

impl From<Graph> for GraphRow {
	fn from(graph: Graph) -> Self {
		let schemas: Vec<_> = graph
			.schemas
			.into_iter()
			.map(|schema| ffi::GlowcapLoamGraphSchema {
				id: schema.id,
				version: schema.version,
			})
			.collect();
		let verbs: Vec<_> = graph
			.requirement_verbs
			.iter()
			.map(|verb| ffi::GlowcapLoamGraphVerb {
				verb: verb.as_ptr(),
				verb_len: verb.len(),
			})
			.collect();
		let view = ffi::GlowcapLoamGraph {
			schemas: schemas.as_ptr(),
			schema_count: schemas.len(),
			max_pages: graph.max_pages,
			max_payload_bytes: graph.max_payload_bytes,
			max_edges: graph.max_edges,
			requirement_verbs: verbs.as_ptr(),
			requirement_verb_count: verbs.len(),
		};
		Self {
			_names: graph.requirement_verbs,
			_schemas: schemas,
			_verbs: verbs,
			view,
		}
	}
}

pub(super) struct Prepared {
	_rows: Vec<Row>,
	callbacks: Vec<content::Callback>,
	pub declarations: Vec<ffi::GlowcapLoamContent>,
}
impl Prepared {
	/// C already holds shared pointers into this vector. Never take a mutable
	/// slice of it, even if the allocation stays at the same address.
	pub fn into_callbacks(self, owner: &std::rc::Weak<super::AttachmentInner>) -> Vec<content::Callback> {
		for callback in &self.callbacks {
			callback.owner.get_or_init(|| owner.clone());
		}
		self.callbacks
	}

	pub fn new(registrations: Vec<Registration>, diagnostics: Rc<ContextInner>, host_id: u64) -> Self {
		let mut rows = Vec::with_capacity(registrations.len());
		let mut callbacks = Vec::with_capacity(registrations.len());
		for registration in registrations {
			let methods = registration
				.methods
				.iter()
				.map(|method| ffi::GlowcapLoamMethod {
					verb: method.verb.as_ptr(),
					verb_len: method.verb.len(),
					retry: match method.retry {
						Retry::ReadOnly => 0,
						Retry::Idempotent => 1,
						Retry::Receipt => 2,
					},
				})
				.collect();
			rows.push(Row {
				schema: registration.schema,
				version: registration.version,
				_names: registration.methods,
				methods,
				graph: registration.graph.map(GraphRow::from),
			});
			callbacks.push(content::Callback {
				content: registration.content,
				diagnostics: Rc::clone(&diagnostics),
				host_id,
				owner: Default::default(),
			});
		}
		let declarations = rows
			.iter()
			.zip(&callbacks)
			.map(|(row, callback)| ffi::GlowcapLoamContent {
				schema: row.schema,
				version: row.version,
				context: (callback as *const content::Callback).cast_mut().cast(),
				methods: row.methods.as_ptr(),
				method_count: row.methods.len(),
				requirement: Some(content::requirement),
				invoke: Some(content::invoke),
				admit_forward: callback
					.content
					.forward_admission()
					.map(|_| content::admit_forward as ffi::GlowcapLoamForwardFn),
				references: Some(content::references),
				dependent_requirement: Some(content::dependent_requirement),
				graph: row.graph.as_ref().map_or(core::ptr::null(), |graph| &graph.view),
			})
			.collect();

		Self {
			_rows: rows,
			callbacks,
			declarations,
		}
	}
}
