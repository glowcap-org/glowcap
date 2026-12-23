//! What a turn reads from the session: the workspace, and the room's members.
use super::super::{Step, Turn, failure, with_view};
use crate::bot::error::Error;
use serde_json::{Value, json};

/// Print the workspace's revision and intent, as the session holds them now.
pub async fn workspace(turn: &Turn) -> Result<Value, Error> {
	turn.begin()?;
	with_view(turn, |live| async move {
		let snapshot = turn
			.budget
			.within(Step::Call, live.view.snapshot())
			.await
			.ok_or_else(failure::nothing_sent)?
			.map_err(|cause| failure::call(&cause))?;
		let workspace =
			serde_json::to_value(&snapshot.intent).map_err(|cause| Error::state("the workspace snapshot", cause))?;
		Ok(json!({"ok": true, "revision": snapshot.revision.to_string(), "workspace": workspace}))
	})
	.await
}

/// A read scoped to the actual running turn, irrespective of its agent's prompt.
pub async fn members(turn: &Turn) -> Result<Value, Error> {
	turn.begin()?;
	turn.require_running()?;
	with_view(turn, |live| async move {
		let members = turn
			.budget
			.within(Step::Call, live.view.room_members(&turn.conversation))
			.await
			.ok_or_else(failure::nothing_sent)?
			.map_err(|cause| failure::call(&cause))?;
		Ok(json!({"ok": true, "members": members}))
	})
	.await
}
