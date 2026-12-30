//! Private supervision observes one exact installed direct route. Metadata
//! stays in the bounded membership registry, never in a public reply or store.
use super::*;
use std::rc::Rc;

fn callback(input: Invocation<'_>) -> Result<Invocation<'_>> {
	if input.args.len() != 4 {
		return Err(refuse("direct observation takes owner, selection, callback and worker"));
	}
	Ok(Invocation {
		args: &input.args[1..3],
		..input
	})
}
fn target(input: Invocation<'_>, record: &MetadataRecord) -> Result<Option<records::Location>> {
	let workspace::InboxSelection::Direct { id, .. } = inbox::selection(callback(input)?)? else {
		return Err(refuse("direct observation requires a direct callback"));
	};
	let row = record
		.intent
		.conversations
		.as_slice()
		.iter()
		.find_map(|row| match row {
			workspace::Conversation::Direct(row) if row.id == id => Some(row),
			_ => None,
		})
		.ok_or_else(|| refuse("direct conversation retired"))?;
	row.access
		.map(|key| {
			record
				.custody
				.get(custody::Coordinate {
					role: custody::Role::DirectAccess,
					key: key.retag(),
				})
				.map(|field| records::location(&field))
				.ok_or_else(|| refuse("direct route custody absent"))
		})
		.transpose()
}
pub(super) fn requirement(input: Invocation<'_>, root: &Ref) -> Result<Requirement> {
	super::super::retained::authorize(input, root)?;
	inbox::selection(callback(input)?)?;
	Requirement::new(&[Permission::ObserveWorkspace.key()], &[])
}
pub(super) fn references(input: Invocation<'_>, record: &MetadataRecord) -> Result<Vec<ReferenceRequest>> {
	let mut references = inbox::references(callback(input)?, record)?;
	if let Some(location) = target(input, record)? {
		references.push(ReferenceRequest::RestorePage {
			page: location
				.page
				.checked_sub(1)
				.ok_or_else(|| refuse("invalid direct route page"))?,
			field: location.field,
		});
	}
	Ok(references)
}
pub(super) fn invoke<P: Tasks + Deadline + Clone + 'static>(
	owner: &Rc<State<P>>,
	call: &mut Call<'_>,
	input: Invocation<'_>,
) -> Result<Argument> {
	super::super::retained::authorize(input, &owner.writer.root()?)?;
	inbox::invoke(call, callback(input)?)?;
	let retirement = owner
		.memberships
		.worker_retirement(text(&input.args[3])?)
		.ok_or_else(|| refuse("direct worker retired"))?;
	if let Some(location) = target(input, &records::metadata(input)?)? {
		let page = input
			.graph
			.and_then(|pages| pages.get(location.page.checked_sub(1)?))
			.ok_or_else(|| refuse("invalid direct route page"))?;
		let facet = call.page_reference(page, location.field)?;
		retirement.observe(exporter(&owner.writer.host, call, &facet)?)?;
	}
	Ok(Argument::Void)
}
/// Whether two references arrive over one live session. A local reference and a
/// stale one both have none, so two of either pass, and the caller has to read
/// one of them to learn that it is not stale.
pub(in crate::session::managed) fn same_exporter(
	host: &glowcap::Host,
	call: &mut Call<'_>,
	left: &Ref,
	right: &Ref,
) -> Result<bool> {
	Ok(match (exporter(host, call, left)?, exporter(host, call, right)?) {
		(Some(left), Some(right)) => left.same_session(&right),
		(None, None) => true,
		_ => false,
	})
}
/// Whether two references arrive from one server: over one live session, or over
/// two whose Hosts proved the same key. A reference with no live session arrives
/// from nowhere this can prove.
pub(super) fn same_host(host: &glowcap::Host, call: &mut Call<'_>, left: &Ref, right: &Ref) -> Result<bool> {
	let (Some(left), Some(right)) = (exporter(host, call, left)?, exporter(host, call, right)?) else {
		return Ok(false);
	};
	if left.same_session(&right) {
		return Ok(true);
	}
	let proved = rooms_glowcap::routes::proved_host(&left)?;
	Ok(proved.is_some() && proved == rooms_glowcap::routes::proved_host(&right)?)
}
/// The live session a capability is exported on, in this Host, in a dependent
/// session, or behind a read facade this session made, or none for a local or
/// stale reference.
pub(in crate::session::managed) fn exporter(
	host: &glowcap::Host,
	call: &mut Call<'_>,
	facet: &Ref,
) -> Result<Option<glowcap::Session>> {
	match host.reference_session(facet)? {
		Some(session) => Ok(Some(session.borrowed())),
		None => call.facet_exporter(facet),
	}
}
