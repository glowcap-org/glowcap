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
//! edit that began earlier.
use super::super::updates;
use crate::bot::harness::{
	Act, Edit, Signal, Step, Tool,
	lines::{self, str_at},
};
use rooms_application::live::transcript::MAX_BODY_BYTES;
use serde_json::{Map, Value};
use std::collections::{HashMap, HashSet};

/// The most bytes of content chunks a tool call holds. One transcript body
/// holds no more than [`MAX_BODY_BYTES`], so a call keeps no more of its
/// content than that. A chunk past it is dropped, and the call ends cut, so
/// the transcript shows its body as trimmed.
const MAX_CALL_CONTENT_BYTES: usize = MAX_BODY_BYTES;

/// The most subagents a session announces that the work remembers.
const MAX_SUBAGENTS: usize = 256;
pub(super) const MAX_PRIOR_UPDATES: usize = 4096;
pub(super) const MAX_PRIOR_BYTES: usize = 2 * crate::bot::runner::MAX_LINE_BYTES;

pub(super) struct PriorIdsFull;

#[derive(Default)]
struct PriorBudget {
	entries: usize,
	bytes: usize,
}

impl PriorBudget {
	fn remember(&mut self, ids: &mut HashSet<String>, id: &str) -> Result<(), PriorIdsFull> {
		if ids.contains(id) {
			return Ok(());
		}
		if self.entries == MAX_PRIOR_UPDATES || id.len() > MAX_PRIOR_BYTES - self.bytes {
			return Err(PriorIdsFull);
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
	/// The bytes of content chunks the call holds, which never pass
	/// [`MAX_CALL_CONTENT_BYTES`].
	content_bytes: usize,
	/// Whether a chunk was dropped, so the call ends trimmed.
	cut: bool,
	/// Whether the call's beginning was read.
	begun: bool,
	/// Whether the call's end was read.
	ended: bool,
}

/// Which of the agent's words an update writes.
#[derive(Clone, Copy)]
enum Words {
	/// Its message, whose text answers.
	Message,
	/// Its reasoning.
	Thought,
}

impl Words {
	fn act(self, text: String) -> Act {
		match self {
			Self::Message => Act::Prose(text),
			Self::Thought => Act::Reasoning(text),
		}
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
		self.waiting.clear();
		self.subagents.clear();
		true
	}

	pub(super) fn prior_call(&self, id: &str) -> bool {
		self.prior_calls.contains(id)
	}

	pub(super) fn active_call(&self, id: &str) -> bool {
		!self.prior_call(id) && self.calls.get(id).is_some_and(|call| !call.ended)
	}

	/// Remember work excluded from this audience by stable ID so a later
	/// patch without attribution cannot introduce it again.
	pub(super) fn quarantine(&mut self, update: &Value) -> Result<(), PriorIdsFull> {
		match str_at(update, "/sessionUpdate") {
			Some("tool_call_update" | "tool_call_content_chunk") => {
				if let Some(id) = str_at(update, "/toolCallId") {
					self.old_call(id)?;
					self.calls.remove(id);
					self.waiting.retain(|held| held != id);
				}
			}
			Some("agent_message" | "agent_message_chunk") => {
				if let Some(id) = str_at(update, "/messageId") {
					self.prior_budget.remember(&mut self.prior_messages, id)?;
					self.messages.remove(id);
				}
			}
			Some("agent_thought" | "agent_thought_chunk") => {
				if let Some(id) = str_at(update, "/messageId") {
					self.prior_budget.remember(&mut self.prior_thoughts, id)?;
					self.thoughts.remove(id);
				}
			}
			Some("subagent_update") => {
				if let Some(id) = str_at(update, "/sessionId") {
					self.prior_budget.remember(&mut self.prior_subagents, id)?;
					self.subagents.remove(id);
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

	fn prior_words(&self, words: Words, id: &str) -> bool {
		match words {
			Words::Message => self.prior_messages.contains(id),
			Words::Thought => self.prior_thoughts.contains(id),
		}
	}

	/// Move a listed background call into the prior audience without
	/// charging its ID again.
	fn old_call(&mut self, id: &str) -> Result<(), PriorIdsFull> {
		if let Some(listed) = self.background.take(id) {
			self.prior_calls.insert(listed);
			return Ok(());
		}
		self.prior_budget.remember(&mut self.prior_calls, id)
	}

	/// The steps one `session/update`'s params say. The updates that keep no
	/// record are read by `updates`.
	pub(super) fn read(&mut self, params: &Value) -> Vec<Signal> {
		let Some(update) = params.get("update") else {
			return Vec::new();
		};
		match str_at(update, "/sessionUpdate") {
			Some("agent_message_chunk") => self.chunk(update, Words::Message, params),
			Some("agent_thought_chunk") => self.chunk(update, Words::Thought, params),
			Some("agent_message") => self.replace(update, Words::Message),
			Some("agent_thought") => self.replace(update, Words::Thought),
			Some("tool_call_update") => self.call(update),
			Some("tool_call_content_chunk") => self.call_content(update),
			Some("subagent_update") => {
				self.announced(update);
				Vec::new()
			}
			// A fallback update has no identity tying it to this audience.
			_ if self.separate_audiences => Vec::new(),
			_ => updates::signals(params),
		}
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
		self.messages.clear();
		self.thoughts.clear();
		self.answer.clear();
		self.calls.retain(|_, call| !call.ended);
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
	pub(super) fn listed(&mut self, update: &Value, resumed: bool) -> Result<(), PriorIdsFull> {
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

	/// The answer of the work that ended: the text of the agent's messages
	/// since its last tool call, a paragraph each. Later work starts a new
	/// answer.
	pub(super) fn answer(&mut self) -> String {
		let ids = std::mem::take(&mut self.answer);
		let texts: Vec<&str> = ids
			.iter()
			.filter_map(|id| self.messages.get(id))
			.map(|text| text.trim())
			.filter(|text| !text.is_empty())
			.collect();
		texts.join("\n\n")
	}

	/// Words added to a message. A chunk's text is the step itself.
	fn chunk(&mut self, update: &Value, words: Words, params: &Value) -> Vec<Signal> {
		let id = str_at(update, "/messageId");
		if (self.separate_audiences && id.is_none_or(str::is_empty)) || id.is_some_and(|id| self.prior_words(words, id))
		{
			return Vec::new();
		}
		let text = updates::text(update);
		if let Some(id) = id
			&& (text.is_some() || self.separate_audiences)
		{
			self.began(id, words);
			self.held_texts(words)
				.entry(id.to_owned())
				.or_default()
				.push_str(text.as_deref().unwrap_or_default());
		}
		updates::signals(params)
	}

	/// A message's whole content, replaced. Text that extends what the message
	/// held is the step. Any other replacement rewrites words already shown,
	/// which a step cannot do, so it is kept as the adapter wrote it. An
	/// update with no `content` leaves the message as it was.
	fn replace(&mut self, update: &Value, words: Words) -> Vec<Signal> {
		let (Some(id), Some(content)) = (str_at(update, "/messageId"), update.get("content")) else {
			return Vec::new();
		};
		if (self.separate_audiences && id.is_empty()) || self.prior_words(words, id) {
			return Vec::new();
		}
		let text = lines::texts(content.as_array().into_iter().flatten());
		self.began(id, words);
		let held = self.held_texts(words).entry(id.to_owned()).or_default();
		let added = text.strip_prefix(held.as_str()).map(str::to_owned);
		*held = text;
		match added {
			Some(added) if added.is_empty() => Vec::new(),
			Some(added) => vec![Signal::Step(Step::of(words.act(added)))],
			None => vec![Signal::Step(Step::of(Act::Raw {
				name: str_at(update, "/sessionUpdate").unwrap_or_default().to_owned(),
				line: update.to_string(),
			}))],
		}
	}

	/// The texts that hold `words`.
	fn held_texts(&mut self, words: Words) -> &mut HashMap<String, String> {
		match words {
			Words::Message => &mut self.messages,
			Words::Thought => &mut self.thoughts,
		}
	}

	/// The first words of a message join the answer.
	fn began(&mut self, id: &str, words: Words) {
		if matches!(words, Words::Message) && !self.messages.contains_key(id) {
			self.answer.push(id.to_owned());
		}
	}

	/// Whether `session` is a subagent the parent announced.
	pub(super) fn knows(&self, session: &str) -> bool {
		self.subagents.contains_key(session)
	}

	/// A subagent announced, or its description patched: a field the update
	/// carries replaces the held one, and `null` clears it. Its state is the
	/// child's own, which a turn's record does not hold.
	fn announced(&mut self, update: &Value) {
		let Some(id) = str_at(update, "/sessionId") else {
			return;
		};
		if self.prior_subagents.contains(id) {
			return;
		}
		if self.subagents.len() >= MAX_SUBAGENTS && !self.subagents.contains_key(id) {
			// tolerant: a subagent past the cap is shown as an ordinary tool call.
			return;
		}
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
	}

	/// A tool call's fields, replaced where the update carries them and
	/// cleared where it carries `null`. Its `_meta` is patched the same way,
	/// key by key.
	pub(super) fn call(&mut self, update: &Value) -> Vec<Signal> {
		let Some(id) = str_at(update, "/toolCallId") else {
			return Vec::new();
		};
		let Some(changed) = update.as_object() else {
			return Vec::new();
		};
		self.patch(id, |call| {
			if let Some(fields) = call.fields.as_object_mut() {
				merge(fields, changed);
			}
		})
	}

	/// Content added to a tool call, which its end reads with the rest.
	fn call_content(&mut self, update: &Value) -> Vec<Signal> {
		let (Some(id), Some(content)) = (str_at(update, "/toolCallId"), update.get("content")) else {
			return Vec::new();
		};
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
	/// draft, so the answer starts again. A call a state update listed before
	/// any update named it began before this run, as one does in a session
	/// resumed without replay, and leaves the answer alone. An edit is read
	/// once it holds its diff or ends. A call ends once its status says it
	/// finished, and an ended call takes no more changes.
	fn patch(&mut self, id: &str, change: impl FnOnce(&mut Call)) -> Vec<Signal> {
		if self.prior_calls.contains(id) {
			return Vec::new();
		}
		if !self.calls.contains_key(id) && !self.background.contains(id) {
			self.answer.clear();
		}
		let call = self.calls.entry(id.to_owned()).or_insert_with(|| Call {
			fields: Value::Object(Map::from_iter([("toolCallId".to_owned(), Value::from(id))])),
			content_bytes: 0,
			cut: false,
			begun: false,
			ended: false,
		});
		if call.ended {
			return Vec::new();
		}
		change(call);
		let end = updates::ended(&call.fields, call.cut);
		let waits = !call.begun && end.is_none() && awaits_diff(&call.fields);
		let mut signals = Vec::new();
		if waits {
			if !self.waiting.iter().any(|waiting| waiting == id) {
				self.waiting.push(id.to_owned());
			}
		} else {
			signals.extend(self.begin(id));
		}
		if let (Some(end), Some(call)) = (end, self.calls.get_mut(id)) {
			call.ended = true;
			call.fields = Value::Object(Map::new());
			signals.push(Signal::Step(Step::of(end)));
		}
		signals
	}

	/// The step that begins the call `id`, once.
	fn begin(&mut self, id: &str) -> Option<Signal> {
		self.waiting.retain(|waiting| waiting != id);
		let call = self.calls.get_mut(id).filter(|call| !call.begun)?;
		call.begun = true;
		let fields = &call.fields;
		let tool = handed(&self.subagents, fields)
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
}

/// The handing over a call does when it begins referring only to subagents
/// the session announced: their titles name it and their descriptions are
/// its task. The parent shows what a subagent does only in the call's
/// result.
fn handed(subagents: &HashMap<String, Subagent>, fields: &Value) -> Option<Tool> {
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
	let names: Vec<&str> = referred
		.iter()
		.filter_map(|subagent| subagent.title.as_deref())
		.collect();
	let tasks: Vec<&str> = referred
		.iter()
		.filter_map(|subagent| subagent.description.as_deref())
		.collect();
	Some(Tool::Agent {
		name: (!names.is_empty()).then(|| names.join(", ")),
		summary: None,
		task: tasks.join("\n\n"),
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

/// Whether a call is an edit whose diff has not arrived.
fn awaits_diff(fields: &Value) -> bool {
	str_at(fields, "/kind") == Some("edit") && diffs(fields).is_empty()
}

/// An edit of one file, from the one diff the call holds and its one
/// change: the hunks of its git patch, or none when the agent gave the
/// change without its text.
fn edited(fields: &Value) -> Option<Tool> {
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

/// `held` patched by `patch`: each key it carries replaces the held one, a
/// `null` removes it, and a `_meta` object patches the held one key by key.
/// A call's id names it and is never patched.
fn merge(held: &mut Map<String, Value>, patch: &Map<String, Value>) {
	for (name, value) in patch.iter().filter(|(name, _)| *name != "toolCallId") {
		match (held.get_mut(name), value) {
			(_, Value::Null) => {
				held.remove(name);
			}
			(Some(Value::Object(inner)), Value::Object(meta)) if name == "_meta" => merge(inner, meta),
			(_, value) => {
				held.insert(name.clone(), value.clone());
			}
		}
	}
}
