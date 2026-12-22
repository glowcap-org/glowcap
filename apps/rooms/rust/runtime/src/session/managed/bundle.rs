//! Boot credentials are transient acquisition input. Loam saves exact custody.
use super::{Import, Session, custody};
use glowcap::{CaptpVersion, Ref, Result, loam, parse_sturdyref};
use rooms_application::{
	content::session::workspace::Intent,
	fields::List,
	server::operations::{Kind, bundle::Draft},
};
use rooms_glowcap::client::{Deadline, Tasks, workspace::OperationsSelection};
use std::num::NonZeroU64;

/// Exact credential recipes, independent of the selected directory route.
pub struct OperationsBundle<'a> {
	pub draft: &'a Draft,
	pub first: custody::FieldKey<()>,
}

impl<P: Tasks + Deadline + Clone + 'static> Session<P> {
	/// Fetch only the pasted credential set through its actual exporter, then atomically replace the selected bundle. No bearer text
	/// enters workspace intent, and partial acquisition cannot change selection.
	/// The embedding supplies fresh data coordinates for this stable attempt.
	/// Replay keeps them, its expected revision, and its original snapshot.
	/// Boot credentials independently authorize lookup. The supplied session
	/// source must still admit custody and workspace replacement at commit.
	/// Preparation borrows the draft. Only resolved imports own URI copies.
	/// The candidate clones the current intent after validation. Only fields
	/// missing from the candidate can be released.
	pub async fn acquire_operations(
		&self,
		source: &Ref,
		expected: u64,
		intent: &Intent,
		bundle: OperationsBundle<'_>,
	) -> Result<Intent> {
		let OperationsBundle { draft, first } = bundle;
		if !draft.is_empty() && !draft.ready() {
			return Err(loam::refusal("operations credentials are incomplete"));
		}
		i64::try_from(expected).map_err(|_| loam::refusal("invalid workspace revision"))?;
		let count = draft.entries().len();
		let operator_count = usize::from(draft.entries().any(|(cap, _)| cap.kind == Kind::Operator));
		let mut prepared = Vec::with_capacity(count);
		let mut selection = OperationsSelection {
			operators: List::new(Vec::with_capacity(operator_count))
				.ok_or_else(|| loam::refusal("operations selection capacity"))?,
			operations: List::new(Vec::with_capacity(count - operator_count))
				.ok_or_else(|| loam::refusal("operations selection capacity"))?,
		};
		for (index, (cap, uri)) in draft.entries().enumerate() {
			let slot = first
				.slot()
				.get()
				.checked_add(index as u64)
				.and_then(NonZeroU64::new)
				.ok_or_else(|| loam::refusal("custody coordinate exhausted"))?;
			let key = custody::FieldKey::new(slot, first.generation());
			prepared.push(selection.select(cap.kind, key)?);
			parse_sturdyref(uri, CaptpVersion::V1_0)?;
			if uri.len() > loam::ReferenceRequest::MAX_URI_BYTES {
				return Err(loam::refusal("operations recipe exceeds its limit"));
			}
		}
		let mut next = intent.clone();
		next.operators = selection.operators;
		next.operations = selection.operations;
		let releases: Vec<_> = intent
			.operators
			.as_slice()
			.iter()
			.map(|key| custody::Coordinate {
				role: custody::Role::Operator,
				key: key.retag(),
			})
			.chain(intent.operations.as_slice().iter().map(|row| row.handle))
			.filter(|coordinate| !next.coordinates().any(|selected| selected == *coordinate))
			.collect();
		if releases.len() > rooms_application::content::session::records::FIELDS_PER_PAGE {
			return Err(loam::refusal("release bundle exceeds one custody page"));
		}
		// Validate the entire scalar request before any remote lookup. The
		// Host resolves each recipe at its own exporter, independently of display scope.
		let mut imports = Vec::with_capacity(count);
		for (coordinate, (_, uri)) in prepared.into_iter().zip(draft.entries()) {
			let reference = self
				.state
				.platform
				.within(
					rooms_application::room::authority::REQUEST_TIMEOUT_MS,
					self.state.writer.host.enliven(uri),
				)
				.await
				.ok_or_else(|| loam::refusal("operations acquisition did not answer"))??;
			imports.push(Import {
				coordinate,
				reference,
				uri: Some(uri.to_owned()),
			});
		}
		self.acquire_workspace(source, expected, imports, &releases, &next)
			.await?;
		Ok(next)
	}
}
