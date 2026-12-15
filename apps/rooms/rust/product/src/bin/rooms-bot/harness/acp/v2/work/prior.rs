//! The work of earlier audiences when several conversations share one ACP
//! session. Each id of that work is remembered, within a budget, so a late
//! update without attribution cannot bring it into the current audience.
use super::{AudienceLimit, Key, MAX_PRIOR_BYTES, MAX_PRIOR_UPDATES, Work, retained, text};
use crate::bot::harness::lines::str_at;
use serde_json::Value;
use std::collections::HashSet;

#[derive(Default)]
pub(super) struct PriorBudget {
	entries: usize,
	bytes: usize,
}

impl PriorBudget {
	pub(super) fn remember(&mut self, ids: &mut HashSet<String>, id: &str) -> Result<(), AudienceLimit> {
		if ids.contains(id) {
			return Ok(());
		}
		if self.entries == MAX_PRIOR_UPDATES || id.len() > MAX_PRIOR_BYTES - self.bytes {
			return Err(AudienceLimit::PriorIds);
		}
		ids.insert(id.to_owned());
		self.entries += 1;
		self.bytes += id.len();
		Ok(())
	}

	pub(super) fn release(&mut self, id: &str) {
		self.entries -= 1;
		self.bytes -= id.len();
	}
}

fn background_calls(update: &Value) -> impl Iterator<Item = &str> {
	update
		.get("background")
		.and_then(Value::as_array)
		.into_iter()
		.flatten()
		.filter(|item| str_at(item, "/type") == Some("tool_call"))
		.filter_map(|item| str_at(item, "/toolCallId"))
}

impl Work {
	pub(in crate::bot::harness::acp::v2) fn separate_audience(&mut self) -> bool {
		let budget = &mut self.prior_budget;
		if std::mem::replace(&mut self.separate_audiences, true) {
			self.prior_calls.extend(self.background.drain());
		} else if self
			.background
			.drain()
			.try_for_each(|id| budget.remember(&mut self.prior_calls, &id))
			.is_err()
		{
			return false;
		}
		// Each old ID fences late patches until the child exits. A
		// subagent's calls go with it, because its session is fenced.
		if self
			.calls
			.keys()
			.filter_map(Key::own_id)
			.try_for_each(|id| budget.remember(&mut self.prior_calls, id))
			.is_err()
			|| self
				.messages
				.keys()
				.try_for_each(|id| budget.remember(&mut self.prior_messages, id))
				.is_err()
			|| self
				.thoughts
				.keys()
				.try_for_each(|id| budget.remember(&mut self.prior_thoughts, id))
				.is_err()
			|| self
				.subagents
				.ids()
				.try_for_each(|id| budget.remember(&mut self.prior_subagents, id))
				.is_err()
		{
			return false;
		}
		self.calls.clear();
		self.terminals.clear();
		self.waiting.clear();
		self.subagents.clear();
		self.work_bytes = 0;
		self.clear_text();
		true
	}

	pub(in crate::bot::harness::acp::v2) fn prior_call(&self, id: &str) -> bool {
		self.prior_calls.contains(id)
	}

	pub(in crate::bot::harness::acp::v2) fn active_call(&self, id: &str) -> bool {
		!self.prior_call(id) && self.calls.get(&Key::own(id)).is_some_and(|call| !call.ended())
	}

	/// Remember work excluded from this audience by stable ID so a later
	/// patch without attribution cannot introduce it again.
	pub(in crate::bot::harness::acp::v2) fn quarantine(&mut self, update: &Value) -> Result<(), AudienceLimit> {
		match str_at(update, "/sessionUpdate") {
			Some("tool_call_update" | "tool_call_content_chunk") => {
				if let Some(id) = str_at(update, "/toolCallId") {
					self.old_call(id)?;
					let key = Key::own(id);
					if let Some(call) = self.calls.remove(&key) {
						self.work_bytes -= retained::call_id(&key) + call.field_bytes;
					}
					self.waiting.retain(|held| *held != key);
					self.forget_terminals(|_, terminal| terminal.held_by(&key));
				}
			}
			Some("terminal_update" | "terminal_output_chunk") => {
				if let Some(id) = str_at(update, "/terminalId") {
					let key = Key::own(id);
					// A call of this audience keeps a terminal it holds.
					self.forget_terminals(|held, terminal| *held == key && terminal.waiting());
				}
			}
			Some("agent_message" | "agent_message_chunk") => {
				if let Some(id) = str_at(update, "/messageId") {
					self.prior_budget.remember(&mut self.prior_messages, id)?;
					self.release_text(id, text::Words::Message);
				}
			}
			Some("agent_thought" | "agent_thought_chunk") => {
				if let Some(id) = str_at(update, "/messageId") {
					self.prior_budget.remember(&mut self.prior_thoughts, id)?;
					self.release_text(id, text::Words::Thought);
				}
			}
			Some("subagent_update") => {
				if let Some(id) = str_at(update, "/sessionId") {
					self.prior_budget.remember(&mut self.prior_subagents, id)?;
					self.forget_subagent(id);
				}
			}
			_ => {}
		}
		Ok(())
	}

	/// An untagged patch can follow a record already owned by this audience.
	pub(in crate::bot::harness::acp::v2) fn known_update(&self, update: &Value) -> bool {
		let held = |field: &str| str_at(update, field);
		match held("/sessionUpdate") {
			Some("tool_call_update" | "tool_call_content_chunk") => {
				held("/toolCallId").is_some_and(|id| self.calls.contains_key(&Key::own(id)))
			}
			Some("terminal_update" | "terminal_output_chunk") => {
				held("/terminalId").is_some_and(|id| self.terminals.contains_key(&Key::own(id)))
			}
			Some("agent_message" | "agent_message_chunk") => {
				held("/messageId").is_some_and(|id| self.messages.contains_key(id))
			}
			Some("agent_thought" | "agent_thought_chunk") => {
				held("/messageId").is_some_and(|id| self.thoughts.contains_key(id))
			}
			Some("subagent_update") => held("/sessionId").is_some_and(|id| self.knows(id)),
			Some("session_message") => {
				held("/messageId").is_some_and(|id| self.holds_message(id))
					|| ["/senderSessionId", "/recipientSessionId"]
						.iter()
						.any(|field| held(field).is_some_and(|id| self.knows(id)))
			}
			Some("session_message_chunk") => held("/messageId").is_some_and(|id| self.holds_message(id)),
			_ => false,
		}
	}

	/// Move a listed background call into the prior audience without
	/// charging its ID again.
	fn old_call(&mut self, id: &str) -> Result<(), AudienceLimit> {
		if let Some(listed) = self.background.take(id) {
			self.prior_calls.insert(listed);
			return Ok(());
		}
		self.prior_budget.remember(&mut self.prior_calls, id)
	}

	/// Note the tool calls a `state_update` lists as background work.
	pub(in crate::bot::harness::acp::v2) fn listed(
		&mut self,
		update: &Value,
		resumed: bool,
	) -> Result<(), AudienceLimit> {
		let mut calls = background_calls(update);
		if !self.separate_audiences {
			self.background.extend(calls.map(str::to_owned));
		} else if resumed {
			calls.try_for_each(|id| self.old_call(id))?;
		} else {
			calls
				.filter(|id| !self.prior_calls.contains(*id))
				.try_for_each(|id| self.prior_budget.remember(&mut self.background, id))?;
		}
		Ok(())
	}
}
