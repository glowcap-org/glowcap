//! What the agent's work says and does, read from version 2 updates. Version
//! 2 names each message and tool call by id and patches it as it changes: a
//! chunk adds to a message, a message update replaces its content, and a tool
//! call update replaces the fields it carries. The record keeps each one as
//! its updates left it, so a replacement can be told from an addition and a
//! tool call is read where it begins and where it ends. The subagents the
//! session announces are kept for the session's life, so a tool call that
//! hands them their tasks reads as handing them over. An edit is read once
//! its diff says what changed, which an agent may send only as the edit
//! ends, or once anything else happens first, so no step comes before the
//! edit that began earlier. A call named before the agent has written its
//! input begins at its own next update, which says what the call does.
use super::super::{bounds::MAX_SUBAGENTS, updates};
use crate::bot::harness::{Act, Signal, Step, lines::str_at};
use fields::{announces, awaits_diff, edited, handed};
use rooms_application::live::transcript::MAX_BODY_BYTES;
use serde_json::{Map, Value};
use std::collections::{HashMap, HashSet};
use text::TextBudget;

mod fields;
mod retained;
mod terminals;
mod text;
#[cfg(test)]
pub(super) use retained::MAX_WORK_BYTES;
#[cfg(test)]
pub(super) use text::MAX_CURRENT_TEXT_BYTES;

/// The most bytes of content chunks a tool call holds. One transcript body
/// holds no more than [`MAX_BODY_BYTES`], so a call keeps no more of its
/// content than that. A chunk past it is dropped, and the call ends cut, so
/// the transcript shows its body as trimmed.
const MAX_CALL_CONTENT_BYTES: usize = MAX_BODY_BYTES;

pub(super) const MAX_PRIOR_UPDATES: usize = 4096;
pub(super) const MAX_PRIOR_BYTES: usize = 2 * crate::bot::runner::MAX_LINE_BYTES;

#[derive(Debug)]
pub(super) enum AudienceLimit {
	PriorIds,
	CurrentText,
	CurrentWork,
}

impl AudienceLimit {
	pub(super) fn detail(&self) -> &'static str {
		match self {
			Self::PriorIds => "too many prior ACP work IDs to keep the audience isolated",
			Self::CurrentText => "the shared agent exceeded its text or message ID limit",
			Self::CurrentWork => "the shared agent exceeded its active tool or subagent work limit",
		}
	}
}

#[derive(Default)]
struct PriorBudget {
	entries: usize,
	bytes: usize,
}

impl PriorBudget {
	fn remember(&mut self, ids: &mut HashSet<String>, id: &str) -> Result<(), AudienceLimit> {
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

	fn release(&mut self, id: &str) {
		self.entries -= 1;
		self.bytes -= id.len();
	}
}

/// The messages and tool calls of the session's work, as their updates left
/// them. Each turn starts a new record, and keeps only the tool calls still
/// under way.
#[derive(Default)]
pub(super) struct Work {
	/// Work and child sessions belonging to earlier audiences.
	prior_calls: HashSet<String>,
	prior_messages: HashSet<String>,
	prior_thoughts: HashSet<String>,
	prior_subagents: HashSet<String>,
	prior_budget: PriorBudget,
	text_budget: TextBudget,
	work_bytes: usize,
	pub(super) separate_audiences: bool,
	/// The text of each message the agent wrote, by id.
	messages: HashMap<String, String>,
	/// The text of each thought, by id. Thoughts name their ids apart from
	/// messages.
	thoughts: HashMap<String, String>,
	/// The agent's messages since its last tool call began, in the order each
	/// began. Their text is the answer when the work ends.
	answer: Vec<String>,
	/// Each tool call as its updates left it.
	calls: HashMap<String, Call>,
	/// The terminals the calls run their commands in, by terminal id.
	terminals: HashMap<String, terminals::Terminal>,
	/// The edits that wait for their diff to be read, in the order each
	/// began.
	waiting: Vec<String>,
	/// The tool calls a state update listed as background work.
	background: HashSet<String>,
	/// The subagents `subagent_update` announced, by session id. The
	/// association outlives a turn, so the record keeps them across turns.
	subagents: HashMap<String, Subagent>,
}

/// A subagent session as its parent describes it.
#[derive(Default)]
struct Subagent {
	title: Option<String>,
	description: Option<String>,
}

/// One tool call.
struct Call {
	/// Its fields, as a `tool_call_update` names them, always an object. An
	/// ended call keeps none: it stays only so a late update is recognized.
	fields: Value,
	/// Space charged for the call's fields, excluding its stable identity.
	field_bytes: usize,
	/// The bytes of its content chunks and of what its terminals wrote,
	/// which together never pass [`MAX_CALL_CONTENT_BYTES`].
	content_bytes: usize,
	/// The terminals it holds, in the order its content first named them.
	terminals: Vec<String>,
	/// Whether a chunk was dropped, or a terminal it named could not be
	/// held, so the call ends trimmed.
	cut: bool,
	/// Where the call is in its life.
	phase: Phase,
}

/// Where a tool call is in its life, as its updates have shown it.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Phase {
	/// Its beginning is not read yet. It is new, or an edit waiting for its
	/// diff.
	Unbegun,
	/// Named while the agent still writes its input, so the update said only
	/// a placeholder for what the call does. It begins at its own next update
	/// or at its end, and nothing else the agent writes begins it.
	Announced,
	/// Its beginning was read.
	Begun,
	/// Its end was read.
	Ended,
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
	pub(super) fn separate_audience(&mut self) -> bool {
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
		// Each old ID fences late patches until the child exits.
		if self
			.calls
			.keys()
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
				.keys()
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

	pub(super) fn prior_call(&self, id: &str) -> bool {
		self.prior_calls.contains(id)
	}

	pub(super) fn active_call(&self, id: &str) -> bool {
		!self.prior_call(id) && self.calls.get(id).is_some_and(|call| call.phase != Phase::Ended)
	}

	/// Remember work excluded from this audience by stable ID so a later
	/// patch without attribution cannot introduce it again.
	pub(super) fn quarantine(&mut self, update: &Value) -> Result<(), AudienceLimit> {
		match str_at(update, "/sessionUpdate") {
			Some("tool_call_update" | "tool_call_content_chunk") => {
				if let Some(id) = str_at(update, "/toolCallId") {
					self.old_call(id)?;
					if let Some(call) = self.calls.remove(id) {
						self.work_bytes -= retained::call_id(id) + call.field_bytes;
					}
					self.waiting.retain(|held| held != id);
					self.forget_terminals(|_, terminal| terminal.held_by(id));
				}
			}
			Some("terminal_update" | "terminal_output_chunk") => {
				if let Some(id) = str_at(update, "/terminalId") {
					// A call of this audience keeps a terminal it holds.
					self.forget_terminals(|held, terminal| held == id && terminal.waiting());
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
					if let Some(subagent) = self.subagents.remove(id) {
						self.work_bytes -= subagent.size(id);
					}
				}
			}
			_ => {}
		}
		Ok(())
	}

	/// An untagged patch can follow a record already owned by this audience.
	pub(super) fn known_update(&self, update: &Value) -> bool {
		match str_at(update, "/sessionUpdate") {
			Some("tool_call_update" | "tool_call_content_chunk") => {
				str_at(update, "/toolCallId").is_some_and(|id| self.calls.contains_key(id))
			}
			Some("terminal_update" | "terminal_output_chunk") => {
				str_at(update, "/terminalId").is_some_and(|id| self.terminals.contains_key(id))
			}
			Some("agent_message" | "agent_message_chunk") => {
				str_at(update, "/messageId").is_some_and(|id| self.messages.contains_key(id))
			}
			Some("agent_thought" | "agent_thought_chunk") => {
				str_at(update, "/messageId").is_some_and(|id| self.thoughts.contains_key(id))
			}
			Some("subagent_update") => str_at(update, "/sessionId").is_some_and(|id| self.knows(id)),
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

	/// The steps one `session/update`'s params say. The updates that keep no
	/// record are read by `updates`.
	pub(super) fn read(&mut self, params: &Value) -> Result<Vec<Signal>, AudienceLimit> {
		let Some(update) = params.get("update") else {
			return Ok(Vec::new());
		};
		let signals = match str_at(update, "/sessionUpdate") {
			Some("agent_message_chunk") => self.chunk(update, text::Words::Message, params)?,
			Some("agent_thought_chunk") => self.chunk(update, text::Words::Thought, params)?,
			Some("agent_message") => self.replace(update, text::Words::Message)?,
			Some("agent_thought") => self.replace(update, text::Words::Thought)?,
			Some("tool_call_update") => self.call(update)?,
			Some("tool_call_content_chunk") => self.call_content(update)?,
			Some("terminal_output_chunk") => {
				self.terminal_wrote(update)?;
				Vec::new()
			}
			Some("terminal_update") => {
				self.terminal_updated(update)?;
				Vec::new()
			}
			Some("subagent_update") => {
				self.announced(update)?;
				Vec::new()
			}
			// A fallback update has no identity tying it to this audience.
			_ if self.separate_audiences => Vec::new(),
			_ => updates::signals(params),
		};
		Ok(signals)
	}

	/// The run's prompts joined the work here, so what the agent said before
	/// is not the answer.
	pub(super) fn restart(&mut self) {
		self.answer.clear();
	}

	/// A new turn starts. Its answer and words are its own, and a tool call
	/// still under way, such as background work, is read on to its end.
	pub(super) fn next_turn(&mut self) {
		self.waiting.clear();
		self.clear_text();
		self.ended();
		self.calls.retain(|id, call| {
			let ended = call.phase == Phase::Ended;
			if self.separate_audiences && ended {
				self.work_bytes -= retained::call_id(id);
			}
			!ended
		});
		self.background.retain(|id| {
			let running = self.calls.contains_key(id);
			if self.separate_audiences && !running {
				self.prior_budget.release(id);
			}
			running
		});
	}

	/// Read each edit that waits for its diff, because the adapter wrote
	/// `message`, which is not an update of that edit and so comes after it.
	pub(super) fn before(&mut self, message: &Value) -> Vec<Signal> {
		if message.get("method").is_none() || self.waiting.is_empty() {
			return Vec::new();
		}
		let patched = match str_at(message, "/params/update/sessionUpdate") {
			Some("tool_call_update" | "tool_call_content_chunk") => str_at(message, "/params/update/toolCallId"),
			_ => None,
		};
		let ids: Vec<String> = self
			.waiting
			.iter()
			.filter(|id| Some(id.as_str()) != patched)
			.cloned()
			.collect();
		ids.iter().flat_map(|id| self.begin(id)).collect()
	}

	/// Note the tool calls a `state_update` lists as background work.
	pub(super) fn listed(&mut self, update: &Value, resumed: bool) -> Result<(), AudienceLimit> {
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

	/// Whether `session` is a subagent the parent announced.
	pub(super) fn knows(&self, session: &str) -> bool {
		self.subagents.contains_key(session)
	}

	/// A subagent announced, or its description patched: a field the update
	/// carries replaces the held one, and `null` clears it. Its state is the
	/// child's own, which a turn's record does not hold.
	fn announced(&mut self, update: &Value) -> Result<(), AudienceLimit> {
		let Some(id) = str_at(update, "/sessionId") else {
			return Ok(());
		};
		if self.prior_subagents.contains(id) {
			return Ok(());
		}
		if self.subagents.len() >= MAX_SUBAGENTS && !self.subagents.contains_key(id) {
			// tolerant: a subagent past the cap is shown as an ordinary tool call.
			return Ok(());
		}
		let previous = self.subagents.get(id).map_or(0, |subagent| subagent.size(id));
		let subagent = self.subagents.entry(id.to_owned()).or_default();
		for (field, held) in [
			("title", &mut subagent.title),
			("description", &mut subagent.description),
		] {
			match update.get(field) {
				None => {}
				Some(value) => *held = value.as_str().map(str::to_owned),
			}
		}
		if self.separate_audiences {
			retained::replace(&mut self.work_bytes, previous, subagent.size(id))?;
		}
		Ok(())
	}

	/// A tool call's fields, replaced where the update carries them and
	/// cleared where it carries `null`. Its `_meta` is patched the same way,
	/// key by key.
	pub(super) fn call(&mut self, update: &Value) -> Result<Vec<Signal>, AudienceLimit> {
		let Some(id) = str_at(update, "/toolCallId") else {
			return Ok(Vec::new());
		};
		let Some(changed) = update.as_object() else {
			return Ok(Vec::new());
		};
		let measure = self.separate_audiences;
		self.patch(id, |call| {
			if let Some(fields) = call.fields.as_object_mut() {
				retained::merge(fields, changed, measure.then_some(&mut call.field_bytes));
			}
		})
	}

	/// Content added to a tool call, which its end reads with the rest.
	fn call_content(&mut self, update: &Value) -> Result<Vec<Signal>, AudienceLimit> {
		let (Some(id), Some(content)) = (str_at(update, "/toolCallId"), update.get("content")) else {
			return Ok(Vec::new());
		};
		let measure = self.separate_audiences;
		self.patch(id, |call| {
			let Some(fields) = call.fields.as_object_mut() else {
				return;
			};
			if call.cut {
				return;
			}
			let size = content.to_string().len();
			if call.content_bytes.saturating_add(size) > MAX_CALL_CONTENT_BYTES {
				// tolerant: a call's content is capped, and a longer output ends
				// as a trimmed body.
				call.cut = true;
				return;
			}
			call.content_bytes += size;
			if measure {
				retained::append(&mut call.field_bytes, fields.get("content"), content);
			}
			let held = fields.entry("content").or_insert_with(|| Value::Array(Vec::new()));
			match held.as_array_mut() {
				Some(held) => held.push(content.clone()),
				// tolerant: content that is not a list is malformed, and the
				// content added replaces it.
				None => *held = Value::Array(vec![content.clone()]),
			}
		})
	}

	/// Change the call `id` and read what the change says. A call begins at
	/// the update that first names it, and what the agent said before it is a
	/// draft, so the answer starts again. A call first named `pending` with
	/// no input is announced before the agent has written what it does, so it
	/// begins at its own next update instead. A call a state update listed
	/// before any update named it began before this run, as one does in a
	/// session resumed without replay, and leaves the answer alone. An edit is
	/// read once it holds its diff or ends. A call ends once its status says
	/// it finished, after it begins, and an ended call takes no more changes.
	fn patch(&mut self, id: &str, change: impl FnOnce(&mut Call)) -> Result<Vec<Signal>, AudienceLimit> {
		if self.prior_calls.contains(id) {
			return Ok(Vec::new());
		}
		let new = !self.calls.contains_key(id);
		if self.separate_audiences && new {
			if self.calls.len() >= MAX_PRIOR_UPDATES {
				return Err(AudienceLimit::CurrentWork);
			}
			retained::replace(&mut self.work_bytes, 0, retained::call_id(id))?;
		}
		if new && !self.background.contains(id) {
			self.answer.clear();
		}
		let call = self.calls.entry(id.to_owned()).or_insert_with(|| Call {
			fields: Value::Object(Map::from_iter([("toolCallId".to_owned(), Value::from(id))])),
			field_bytes: 0,
			content_bytes: 0,
			terminals: Vec::new(),
			cut: false,
			phase: Phase::Unbegun,
		});
		if call.phase == Phase::Ended {
			return Ok(Vec::new());
		}
		let previous = call.field_bytes;
		change(call);
		let named = terminals::named(&call.fields);
		if self.separate_audiences {
			retained::replace(&mut self.work_bytes, previous, call.field_bytes)?;
		}
		self.tie(id, named)?;
		let Some(call) = self.calls.get_mut(id) else {
			return Ok(Vec::new());
		};
		let end = updates::ended(&call.fields, call.cut)
			.map(|end| terminals::with_output(end, &call.terminals, &self.terminals));
		let begins = match call.phase {
			Phase::Begun | Phase::Ended => false,
			_ if end.is_some() => true,
			_ if new && announces(&call.fields) => {
				call.phase = Phase::Announced;
				false
			}
			_ if awaits_diff(&call.fields) => {
				call.phase = Phase::Unbegun;
				if !self.waiting.iter().any(|waiting| waiting == id) {
					self.waiting.push(id.to_owned());
				}
				false
			}
			_ => true,
		};
		let mut signals = Vec::new();
		if begins {
			signals.extend(self.begin(id));
		}
		if let (Some(end), Some(call)) = (end, self.calls.get_mut(id)) {
			call.phase = Phase::Ended;
			call.fields = Value::Object(Map::new());
			call.terminals = Vec::new();
			self.work_bytes -= std::mem::take(&mut call.field_bytes);
			self.forget_terminals(|_, terminal| terminal.held_by(id));
			signals.push(Signal::Step(Step::of(end)));
		}
		Ok(signals)
	}

	/// The step that begins the call `id`, once.
	fn begin(&mut self, id: &str) -> Option<Signal> {
		self.waiting.retain(|waiting| waiting != id);
		let call = self
			.calls
			.get_mut(id)
			.filter(|call| matches!(call.phase, Phase::Unbegun | Phase::Announced))?;
		call.phase = Phase::Begun;
		let fields = &call.fields;
		let tool = handed(&self.subagents, fields, self.separate_audiences)
			.or_else(|| edited(fields))
			.unwrap_or_else(|| updates::tool(fields));
		Some(Signal::Step(Step::of(Act::Begin {
			key: id.to_owned(),
			tool,
		})))
	}
}

#[cfg(test)]
impl Work {
	/// The `_meta` a tool call's updates left it.
	pub(super) fn meta(&self, id: &str) -> Option<Value> {
		self.calls.get(id)?.fields.get("_meta").cloned()
	}

	/// How many terminals the work holds.
	pub(super) fn terminals_held(&self) -> usize {
		self.terminals.len()
	}
}
