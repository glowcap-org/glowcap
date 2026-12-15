//! Which prompt each piece of work came from. The current origin is the
//! message of the prompt the harness last drew into the work under way. A
//! tool call, an agent message or thought, a terminal, and a child session
//! keep the origin current when the agent first sees them, so a later update
//! or question about one names the prompt it began under, even after
//! another prompt joined the work. A terminal a tool call's content names
//! keeps the call's origin. Anything that names none of them takes the
//! current origin.
use crate::bot::harness::{acp::work_origins, lines::str_at};
use serde_json::Value;
use std::collections::{HashMap, VecDeque};

/// The most pieces of work whose origin the agent remembers. The oldest is
/// forgotten first, and a late update of one forgotten takes the current
/// origin.
const MAX_BOUND_ORIGINS: usize = 4096;

#[derive(Default)]
pub(super) struct Origins {
	current: Option<String>,
	/// The origin each piece of work began under, none when it began with no
	/// prompt, by its kind and id.
	bound: HashMap<String, Option<String>>,
	/// The keys of `bound`, oldest first.
	order: VecDeque<String>,
}

impl Origins {
	/// The prompt sent as `message` joined the work under way.
	pub(super) fn take(&mut self, message: String) {
		self.current = Some(message);
	}

	/// The work under way ended, so later work names no prompt until one
	/// joins it.
	pub(super) fn idle(&mut self) {
		self.current = None;
	}

	/// Name the origin of an update of the open session.
	pub(super) fn update(&mut self, update: &mut Value) {
		let keys = update_keys(update);
		self.name(update, keys);
	}

	/// Name the origin of an update of the child session `session`, which
	/// is the origin the child began under.
	pub(super) fn child(&mut self, session: &str, update: &mut Value) {
		let mut keys = vec![key("session", session)];
		keys.extend(update_keys(update));
		self.name(update, keys);
	}

	/// Name the origin of a question's `params`. A question of a child
	/// session names that session.
	pub(super) fn ask(&mut self, child: Option<&str>, params: &mut Value) {
		let mut keys: Vec<String> = child.map(|child| key("session", child)).into_iter().collect();
		for (kind, pointer) in [
			("tool", "/toolCallId"),
			("tool", "/subject/toolCall/toolCallId"),
			("tool", "/subject/toolCallId"),
			("terminal", "/subject/terminalId"),
		] {
			keys.extend(str_at(params, pointer).map(|id| key(kind, id)));
		}
		self.name(params, keys);
	}

	/// Name on `work` the origin of the first of `keys` already seen, or the
	/// current origin when none was, and keep that origin for each key not
	/// seen before.
	fn name(&mut self, work: &mut Value, keys: Vec<String>) {
		let origin = keys
			.iter()
			.find_map(|key| self.bound.get(key))
			.unwrap_or(&self.current)
			.clone();
		for key in keys {
			if self.bound.contains_key(&key) {
				continue;
			}
			if self.order.len() == MAX_BOUND_ORIGINS
				&& let Some(oldest) = self.order.pop_front()
			{
				self.bound.remove(&oldest);
			}
			self.order.push_back(key.clone());
			self.bound.insert(key, origin.clone());
		}
		if let Some(origin) = &origin {
			work_origins::name(work, origin);
		}
	}
}

/// The pieces of work an update names, by kind and id.
fn update_keys(update: &Value) -> Vec<String> {
	let mut keys = Vec::new();
	keys.extend(str_at(update, "/toolCallId").map(|id| key("tool", id)));
	keys.extend(str_at(update, "/terminalId").map(|id| key("terminal", id)));
	match str_at(update, "/sessionUpdate") {
		Some("tool_call_update") => keys.extend(terminals(
			update.get("content").and_then(Value::as_array).map(Vec::as_slice),
		)),
		Some("tool_call_content_chunk") => keys.extend(terminals(update.get("content").map(std::slice::from_ref))),
		Some("agent_message" | "agent_message_chunk" | "agent_thought" | "agent_thought_chunk") => {
			keys.extend(str_at(update, "/messageId").map(|id| key("message", id)));
		}
		Some("subagent_update") => keys.extend(str_at(update, "/sessionId").map(|id| key("session", id))),
		_ => {}
	}
	keys
}

/// The terminals a tool call's `content` names, by kind and id.
fn terminals(content: Option<&[Value]>) -> impl Iterator<Item = String> {
	content
		.into_iter()
		.flatten()
		.filter(|block| str_at(block, "/type") == Some("terminal"))
		.filter_map(|block| str_at(block, "/terminalId"))
		.map(|id| key("terminal", id))
}

fn key(kind: &str, id: &str) -> String {
	format!("{kind}:{id}")
}
