//! The pages of one encoded record, decoded the way a session reads its store.
use rooms_application::content::session::{
	custody::{References, ResourceBinding, Retained, RetainedField},
	records::{self, Encoded, Error, GraphPage, Schema},
	workspace::Record,
};

pub struct Graph<'e, R: References> {
	pub pages: Vec<GraphPage<'e>>,
	fields: Vec<&'e [Retained<'e, R>]>,
}
impl<'e, R: References> Graph<'e, R> {
	pub fn of<C>(encoded: &'e Encoded<'e, R, C>) -> Self {
		let mut graph = Self {
			pages: Vec::new(),
			fields: Vec::new(),
		};
		for payload in &encoded.workspace {
			graph.push(records::WORKSPACE, payload, &[]);
		}
		for page in &encoded.custody {
			graph.push(records::CUSTODY, &page.payload, &page.fields);
		}
		for payload in &encoded.provenance {
			graph.push(records::PROVENANCE, payload, &[]);
		}
		for page in encoded.effects.iter().flatten() {
			graph.push(records::EFFECT, &page.payload, &page.fields);
		}
		graph
	}
	fn push(&mut self, schema: Schema, payload: &'e [u8], fields: &'e [Retained<'e, R>]) {
		self.pages.push(GraphPage {
			schema: schema.id,
			version: schema.version,
			payload,
			field_count: fields.len(),
		});
		self.fields.push(fields);
	}
	/// The field the original record holds at one place.
	pub fn field(&self, page: usize, index: usize) -> Result<&Retained<'e, R>, Error> {
		self.fields
			.get(page)
			.and_then(|fields| fields.get(index))
			.ok_or(Error::Fields)
	}
	pub fn decode<C>(
		&self,
		resource: C,
		restored: impl Fn(&Retained<'_, R>) -> RetainedField<R>,
	) -> Result<Record<R, C>, Error> {
		records::decode_graph(ResourceBinding { resource }, &self.pages, |page, _, index| {
			self.field(page, index).map(&restored)
		})
	}
}
