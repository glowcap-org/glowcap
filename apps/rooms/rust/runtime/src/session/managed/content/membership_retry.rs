//! The person's retry of one membership after it failed: a room's join, a
//! directory's registration, or a direct conversation's opening. The session
//! takes it only for a row its saved intent holds, so the supervision loop
//! never queues an id it cannot match.
use super::*;

/// The one row id a retry names, within the workspace id bound.
fn row(args: &[Argument]) -> Result<&str> {
	let [id] = args else {
		return Err(refuse("a membership retry takes one id"));
	};
	reads::workspace_id(id, "invalid membership id")
}
/// A join, registration, or opening is the person's act, so asking takes
/// workspace interaction.
pub(super) fn requirement(input: Invocation<'_>) -> Result<Requirement> {
	row(input.args)?;
	Requirement::new(&[Permission::InteractWorkspace.key()], &[])
}
/// Hand the retry to the supervision loop, which gives it to that row's
/// membership worker on its next pass.
pub(super) fn invoke(refresh: &super::super::watching::Refresh, input: Invocation<'_>) -> Result<Argument> {
	let id = row(input.args)?;
	let intent = records::decode(input)?.intent;
	let named = |held: &workspace::Id| held.text().as_str() == Some(id);
	let held = intent.directories.as_slice().iter().any(|row| named(&row.id))
		|| intent.conversations.as_slice().iter().any(|row| named(row.id()));
	if !held {
		return Err(refuse("this session holds no membership with that id"));
	}
	refresh.retry(id).map_err(super::super::admission::callback_error)?;
	Ok(Argument::Void)
}
