//! What one `session/update` says the agent did, as steps, for the updates
//! that keep no record. The version 2 client reads the ones that patch a
//! message or tool call by id and hands the rest here.
use super::super::{
	Act, Signal, Step, Tool,
	lines::{self, str_at},
};
use rooms_application::live::transcript::{Item, ItemState};
use serde_json::Value;

/// The steps of one `session/update`'s params. Prose and reasoning arrive as
/// deltas. The asker's own words are already the turn's, and the updates
/// that describe the thread rather than the turn (its commands, settings,
/// title, usage, and state) belong to the thread, which a turn's record does
/// not hold. Every other update, including one the pinned version does not
/// define, is kept as the adapter wrote it.
pub fn signals(params: &Value) -> Vec<Signal> {
	let Some(update) = params.get("update") else {
		return Vec::new();
	};
	let step = |act: Act| vec![Signal::Step(Step::of(act))];
	let raw = || {
		let name = str_at(update, "/sessionUpdate").unwrap_or_default().to_owned();
		step(Act::Raw {
			name,
			line: update.to_string(),
		})
	};
	match str_at(update, "/sessionUpdate") {
		Some("agent_message_chunk") => text(update).map_or_else(raw, |text| step(Act::Prose(text))),
		Some("agent_thought_chunk") => text(update).map_or_else(raw, |text| step(Act::Reasoning(text))),
		Some("plan_update") if str_at(update, "/plan/type") == Some("items") => update
			.pointer("/plan/entries")
			.and_then(checklist)
			.map_or_else(raw, |items| step(Act::Plan { key: None, items })),
		Some("notice") => str_at(update, "/title").map_or_else(raw, |title| {
			step(Act::Raw {
				name: "notice".into(),
				line: title.to_owned(),
			})
		}),
		Some(
			"user_message_chunk"
			| "user_message"
			| "state_update"
			| "replay_complete"
			| "available_commands_update"
			| "config_option_update"
			| "session_info_update"
			| "usage_update",
		) => Vec::new(),
		_ => raw(),
	}
}

/// The text of a chunk whose content is a text block.
pub(super) fn text(update: &Value) -> Option<String> {
	let content = update.get("content")?;
	(str_at(content, "/type") == Some("text"))
		.then(|| str_at(content, "/text").map(str::to_owned))
		.flatten()
}

/// A plan's entries, or none when any entry is not a text with a status the
/// pinned version defines, so nothing is guessed.
fn checklist(entries: &Value) -> Option<Vec<Item>> {
	entries
		.as_array()?
		.iter()
		.map(|entry| {
			let state = match str_at(entry, "/status")? {
				"pending" => ItemState::Pending,
				"in_progress" => ItemState::Active,
				"completed" => ItemState::Done,
				_ => return None,
			};
			Some(Item {
				text: str_at(entry, "/content")?.to_owned(),
				state,
			})
		})
		.collect()
}

/// What a tool call does, from the words ACP gives every tool: its kind, its
/// title, and the files it touches. A kind whose subject the update does not
/// carry, an edit among them, keeps the tool's name and its input as the
/// adapter wrote them. The version 2 client reads an edit's diff.
pub(super) fn tool(update: &Value) -> Tool {
	let title = str_at(update, "/title").unwrap_or_default().to_owned();
	let path = str_at(update, "/locations/0/path").map(str::to_owned);
	let read = match str_at(update, "/kind") {
		Some("read") => path.map(|path| Tool::Read { path }),
		Some("search") => Some(Tool::Search { pattern: title.clone() }),
		Some("execute") => Some(Tool::Run { command: title.clone() }),
		Some("fetch") => Some(Tool::Fetch { target: title.clone() }),
		_ => None,
	};
	read.unwrap_or_else(|| Tool::Other {
		name: str_at(update, "/name").map_or(title, str::to_owned),
		input: update.get("rawInput").map_or_else(String::new, Value::to_string),
	})
}

/// A tool call's end, when its status says it finished, with the text its
/// content holds. A `cancelled` call did not finish its work. `cut` says the
/// call dropped content, and the end carries it on.
pub(super) fn ended(update: &Value, cut: bool) -> Option<Act> {
	let failed = match str_at(update, "/status")? {
		"completed" => false,
		"failed" | "cancelled" => true,
		_ => return None,
	};
	let blocks = update
		.get("content")
		.and_then(Value::as_array)
		.into_iter()
		.flatten()
		.filter(|content| str_at(content, "/type") == Some("content"))
		.filter_map(|content| content.get("content"));
	Some(Act::End {
		key: str_at(update, "/toolCallId")?.to_owned(),
		failed,
		result: lines::texts(blocks),
		cut,
	})
}

#[cfg(test)]
mod tests;
