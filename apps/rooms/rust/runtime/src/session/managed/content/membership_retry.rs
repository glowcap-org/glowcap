//! The person's act on one membership: a retry after it failed (a room's
//! join, a directory's registration, or a direct conversation's opening), a
//! change of its row the person waits on, a retry of a failed leave, or the
//! dismissal of one the place refused for good, under the leave's own id.
//! The session takes an act only for a row its saved intent holds, or a
//! leave in the phase the act needs, so the supervision loop never queues an
//! id it cannot match. Each act
//! answers its generation, and the session's membership reports carry the
//! generation answered for each row and each leave.
use super::*;
use crate::session::managed::{coordination::Leaving, watching::Asked};

/// The one row id an act names, within the workspace id bound.
fn row(args: &[Argument]) -> Result<&str> {
	let [id] = args else {
		return Err(refuse("a membership act takes one id"));
	};
	reads::workspace_id(id, "invalid membership id")
}
/// A join, registration, opening, or leave is the person's act, so asking
/// takes workspace interaction.
pub(super) fn requirement(input: Invocation<'_>) -> Result<Requirement> {
	row(input.args)?;
	Requirement::new(&[Permission::InteractWorkspace.key()], &[])
}
/// Hand the act to the supervision loop, which gives a retry to that row's
/// membership worker, or to its failed leave, on its next pass. The leaving
/// set is the one authority on which leaves failed.
pub(super) fn invoke<P: Tasks + Deadline + Clone + 'static>(
	owner: &super::super::State<P>,
	asked: Asked,
	input: Invocation<'_>,
) -> Result<Argument> {
	let id = row(input.args)?;
	let leave = |held: fn(&Leaving<P>, &str) -> bool| {
		owner
			.leaving
			.borrow()
			.upgrade()
			.is_some_and(|leaving| held(&leaving.borrow(), id))
	};
	let held = match asked {
		Asked::Retry | Asked::Change => {
			let intent = records::decode(input)?.intent;
			let named = |held: &workspace::Id| held.text().as_str() == Some(id);
			intent.directories.as_slice().iter().any(|row| named(&row.id))
				|| intent.conversations.as_slice().iter().any(|row| named(row.id()))
		}
		Asked::RetryLeave => leave(Leaving::failed),
		Asked::DismissLeave => leave(Leaving::refused),
	};
	if !held {
		return Err(refuse("this session holds no membership with that id"));
	}
	let generation = owner
		.discovery_refresh
		.act(id, asked)
		.map_err(super::super::admission::callback_error)?;
	let generation = i64::try_from(generation).map_err(|_| refuse("membership act generations exhausted"))?;
	Ok(Argument::Integer(generation))
}
