//! What a tool call's fields say about it before it begins: whether the
//! agent has written its input yet, whether it is an edit waiting for its
//! diff, and the tool a handing over or an edit of one file is.
use super::{Subagent, retained};
use crate::bot::harness::{
	Edit, Tool,
	lines::{self, str_at},
};
use serde_json::{Map, Value};
use std::collections::HashMap;

/// The handing over a call does when it begins referring only to subagents
/// the session announced: their titles name it and their descriptions are
/// its task. The parent shows what a subagent does only in the call's
/// result.
pub(super) fn handed(subagents: &HashMap<String, Subagent>, fields: &Value, separate_audiences: bool) -> Option<Tool> {
	let referred: Vec<&Subagent> = fields
		.get("content")?
		.as_array()?
		.iter()
		.filter(|content| str_at(content, "/type") == Some("session"))
		.map(|content| subagents.get(str_at(content, "/sessionId")?))
		.collect::<Option<_>>()?;
	if referred.is_empty() {
		return None;
	}
	let names = referred.iter().filter_map(|subagent| subagent.title.as_deref());
	let tasks = referred.iter().filter_map(|subagent| subagent.description.as_deref());
	let names = retained::join_summary(names, ", ", separate_audiences);
	Some(Tool::Agent {
		name: names,
		summary: None,
		task: retained::join_summary(tasks, "\n\n", separate_audiences).unwrap_or_default(),
		steps_named: false,
	})
}

/// The diffs a call's content holds.
fn diffs(fields: &Value) -> Vec<&Value> {
	let content = fields.get("content").and_then(Value::as_array);
	content
		.into_iter()
		.flatten()
		.filter(|content| str_at(content, "/type") == Some("diff"))
		.collect()
}

/// Whether a call's update names it before its input: `pending`, with no
/// input or an empty one. The agent is still writing what the call does.
pub(super) fn announces(fields: &Value) -> bool {
	str_at(fields, "/status") == Some("pending")
		&& fields
			.get("rawInput")
			.is_none_or(|input| input.is_null() || input.as_object().is_some_and(Map::is_empty))
}

/// Whether a call is an edit whose diff has not arrived.
pub(super) fn awaits_diff(fields: &Value) -> bool {
	str_at(fields, "/kind") == Some("edit") && diffs(fields).is_empty()
}

/// An edit of one file, from the one diff the call holds and its one
/// change: the hunks of its git patch, or none when the agent gave the
/// change without its text.
pub(super) fn edited(fields: &Value) -> Option<Tool> {
	let [diff] = diffs(fields)[..] else {
		return None;
	};
	let changes = diff.get("changes").and_then(Value::as_array)?;
	let [change] = changes.as_slice() else {
		return None;
	};
	let path = str_at(change, "/path")?.to_owned();
	let patch = diff
		.get("patch")
		.filter(|patch| str_at(patch, "/format") == Some("git_patch"))
		.and_then(|patch| str_at(patch, "/text"));
	let hunks = patch.and_then(lines::hunks).unwrap_or_default();
	Some(Tool::Edit {
		path,
		edit: Edit::Patch {
			hunks: hunks.to_owned(),
		},
	})
}
