//! What the agent's work says and does, read from version 2 updates. Version
//! 2 names each message and tool call by id and patches it as it changes: a
//! chunk adds to a message, a message update replaces its content, and a tool
//! call update replaces the fields it carries. The record keeps each one as
//! its updates left it, so a replacement can be told from an addition and a
//! tool call is read where it begins and where it ends. A tool call or
//! terminal is held under its session and its id, because ids are unique
//! only within one session. The subagents the session announces are kept for
//! the session's life, and `subagents` reads their work. An edit is read once
//! its diff says what changed, which an agent may send only as the edit
//! ends, or once anything else happens first, so no step comes before the
//! edit that began earlier. A call named before the agent has written its
//! input begins at its own next update, which says what the call does.
use super::super::{bounds::Children, updates};
use crate::bot::harness::{Act, Signal, Step, lines::str_at};
use fields::{announces, awaits_diff, edited, referred};
use prior::PriorBudget;
use rooms_application::live::transcript::MAX_BODY_BYTES;
use serde_json::{Map, Value};
use std::collections::{HashMap, HashSet};
use subagents::{Ended, Subagent};
use text::TextBudget;

mod fields;
mod prior;
mod retained;
mod subagents;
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
			Self::CurrentWork => "the agent exceeded its active tool or subagent work limit",
		}
	}
}

/// A tool call or terminal: the session whose work it is, none for the
/// agent the turn asked and a subagent's session otherwise, and its id
/// within that session.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub(super) struct Key {
	owner: Option<String>,
	id: String,
}

impl Key {
	fn new(owner: Option<&str>, id: &str) -> Self {
		Self {
			owner: owner.map(str::to_owned),
			id: id.to_owned(),
		}
	}

	/// A tool call or terminal of the agent the turn asked.
	pub(super) fn own(id: &str) -> Self {
		Self::new(None, id)
	}

	/// The id, when the work is the agent's own.
	fn own_id(&self) -> Option<&str> {
		self.owner.is_none().then_some(self.id.as_str())
	}

	/// The bytes the key holds.
	fn len(&self) -> usize {
		self.id.len() + self.owner.as_ref().map_or(0, String::len)
	}

	/// The key the steps of this call carry. The record shows a subagent's
	/// steps among the turn's own when it cannot hold the subagent's
	/// transcript, where a subagent's id could meet one of the turn's, so a
	/// subagent's key names its session too.
	fn record(&self) -> String {
		match &self.owner {
			None => self.id.clone(),
			Some(owner) => format!("{owner}/{}", self.id),
		}
	}

	/// `act`, the beginning or the end of this call, as its step: under the
	/// call's [`Key::record`], within the step of the subagent whose work it
	/// is. An update names a call by its id alone, so an end read from one
	/// takes the call's whole key here.
	fn step(&self, act: Act) -> Signal {
		let act = match act {
			Act::End {
				failed, result, cut, ..
			} => Act::End {
				key: self.record(),
				failed,
				result,
				cut,
			},
			act => act,
		};
		Signal::Step(Step::of(act).within(self.owner.as_deref()))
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
	/// The ids of messages between the parent and a subagent that a newer
	/// task or answer replaced in the turn.
	prior_session_messages: HashSet<String>,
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
	calls: HashMap<Key, Call>,
	/// The terminals the calls run their commands in.
	terminals: HashMap<Key, terminals::Terminal>,
	/// The edits that wait for their diff to be read, in the order each
	/// began.
	waiting: Vec<Key>,
	/// The tool calls a state update listed as background work.
	background: HashSet<String>,
	/// The subagents `subagent_update` announced. The association outlives
	/// a turn, so the record keeps them across turns.
	subagents: Children<Subagent>,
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
	terminals: Vec<Key>,
	/// Whether a chunk was dropped, or a terminal it named could not be
	/// held, so the call ends trimmed.
	cut: bool,
	/// Where the call is in its life.
	phase: Phase,
	/// The subagents it hands their tasks to, whose steps it shows in place
	/// of its own.
	children: Vec<String>,
}

impl Call {
	fn ended(&self) -> bool {
		self.phase == Phase::Ended
	}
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

impl Work {
	/// The steps one `session/update`'s params say. The updates that keep no
	/// record are read by `updates`. The agent's words move it on from the
	/// subagents that are done.
	pub(super) fn read(&mut self, params: &Value) -> Result<Vec<Signal>, AudienceLimit> {
		let Some(update) = params.get("update") else {
			return Ok(Vec::new());
		};
		let kind = str_at(update, "/sessionUpdate");
		let mut signals = match kind {
			Some("agent_message_chunk" | "agent_thought_chunk" | "agent_message" | "agent_thought") => self.moved_on(),
			_ => Vec::new(),
		};
		signals.extend(match kind {
			Some("agent_message_chunk") => self.chunk(update, text::Words::Message, params)?,
			Some("agent_thought_chunk") => self.chunk(update, text::Words::Thought, params)?,
			Some("agent_message") => self.replace(update, text::Words::Message)?,
			Some("agent_thought") => self.replace(update, text::Words::Thought)?,
			Some("tool_call_update") => self.call(update)?,
			Some("tool_call_content_chunk") => self.call_content(update, None)?,
			Some("terminal_output_chunk") => {
				self.terminal_wrote(update, None)?;
				Vec::new()
			}
			Some("terminal_update") => {
				self.terminal_updated(update, None)?;
				Vec::new()
			}
			Some("subagent_update") => {
				self.announced(update, params)?;
				Vec::new()
			}
			Some("session_message") => self.messaged(update, params)?,
			Some("session_message_chunk") => {
				self.message_chunk(update)?;
				Vec::new()
			}
			// A fallback update has no identity tying it to this audience.
			_ if self.separate_audiences => Vec::new(),
			_ => updates::signals(params),
		});
		if signals.is_empty() && self.at_work(update, None) {
			signals.push(Signal::Working);
		}
		Ok(signals)
	}

	/// The run's prompts joined the work here, so what the agent said before
	/// is not the answer.
	pub(super) fn restart(&mut self) {
		self.answer.clear();
	}

	/// The work ended. Each subagent whose run no report says still works
	/// closes with its answer, and a terminal no call named ends with it.
	pub(super) fn ended(&mut self) -> Vec<Signal> {
		self.forget_terminals(|_, terminal| terminal.waiting());
		self.close_settled()
	}

	/// A new turn starts. Its answer and words are its own, and a tool call
	/// still under way, such as background work, is read on to its end. A
	/// subagent's next work shows in a step of the new turn.
	pub(super) fn next_turn(&mut self) {
		self.waiting.clear();
		self.clear_text();
		self.forget_terminals(|_, terminal| terminal.waiting());
		self.unshow_subagents();
		self.calls.retain(|key, call| {
			let ended = call.ended();
			if self.separate_audiences && ended {
				self.work_bytes -= retained::call_id(key);
			}
			!ended
		});
		self.background.retain(|id| {
			let running = self.calls.contains_key(&Key::own(id));
			if self.separate_audiences && !running {
				self.prior_budget.release(id);
			}
			running
		});
	}

	/// Read what waits for the adapter's next line, because it wrote
	/// `message`, which is not an update of that work and so comes after it.
	/// An edit that waits for its diff begins. A run a message handed over
	/// opens, unless `message` goes on handing tasks over: another message
	/// of the parent's, or the call that hands the tasks.
	pub(super) fn before(&mut self, message: &Value) -> Vec<Signal> {
		if message.get("method").is_none() {
			return Vec::new();
		}
		let child = str_at(message, "/params/sessionId").filter(|session| self.knows(session));
		let update = message.pointer("/params/update");
		let kind = update.and_then(|update| str_at(update, "/sessionUpdate"));
		let mut signals = Vec::new();
		if !self.waiting.is_empty() {
			let patched = match kind {
				Some("tool_call_update" | "tool_call_content_chunk") => update
					.and_then(|update| str_at(update, "/toolCallId"))
					.map(|id| Key::new(child, id)),
				_ => None,
			};
			let keys: Vec<Key> = self
				.waiting
				.iter()
				.filter(|key| Some(*key) != patched.as_ref())
				.cloned()
				.collect();
			signals.extend(keys.iter().flat_map(|key| self.begin(key)));
		}
		let handing = child.is_none()
			&& match kind {
				Some("session_message" | "session_message_chunk") => true,
				Some("tool_call_update") => update.is_some_and(|update| self.hands_over(update).is_some()),
				_ => false,
			};
		if !handing {
			signals.extend(self.open_handed());
		}
		signals
	}

	/// A tool call's fields, replaced where the update carries them and
	/// cleared where it carries `null`. Its `_meta` is patched the same way,
	/// key by key.
	pub(super) fn call(&mut self, update: &Value) -> Result<Vec<Signal>, AudienceLimit> {
		self.call_of(update, None)
	}

	/// A tool call's fields patched, as [`Work::call`] does, for the session
	/// `owner`: none for the agent the turn asked, a subagent's otherwise.
	fn call_of(&mut self, update: &Value, owner: Option<&str>) -> Result<Vec<Signal>, AudienceLimit> {
		let Some(id) = str_at(update, "/toolCallId") else {
			return Ok(Vec::new());
		};
		let Some(changed) = update.as_object() else {
			return Ok(Vec::new());
		};
		let measure = self.separate_audiences;
		self.patch(&Key::new(owner, id), |call| {
			if let Some(fields) = call.fields.as_object_mut() {
				retained::merge(fields, changed, measure.then_some(&mut call.field_bytes));
			}
		})
	}

	/// Content added to a tool call of `owner`, which its end reads with the
	/// rest.
	fn call_content(&mut self, update: &Value, owner: Option<&str>) -> Result<Vec<Signal>, AudienceLimit> {
		let (Some(id), Some(content)) = (str_at(update, "/toolCallId"), update.get("content")) else {
			return Ok(Vec::new());
		};
		let measure = self.separate_audiences;
		self.patch(&Key::new(owner, id), |call| {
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

	/// Change the call `key` and read what the change says. A call of the
	/// agent the turn asked begins at the update that first names it, and
	/// moves it on from the subagents that are done. What it said before is
	/// a draft, so the answer starts again. A call first named `pending` with
	/// no input is announced before the agent has written what it does, so it
	/// begins at its own next update instead. A call a state update listed
	/// before any update named it began before this run, as one does in a
	/// session resumed without replay, and leaves the answer alone. An edit is
	/// read once it holds its diff or ends. A call ends once its status says
	/// it finished, after it begins, and an ended call takes no more changes.
	fn patch(&mut self, key: &Key, change: impl FnOnce(&mut Call)) -> Result<Vec<Signal>, AudienceLimit> {
		if key.own_id().is_some_and(|id| self.prior_calls.contains(id)) {
			return Ok(Vec::new());
		}
		let new = !self.calls.contains_key(key);
		if self.separate_audiences && new {
			if self.calls.len() >= MAX_PRIOR_UPDATES {
				return Err(AudienceLimit::CurrentWork);
			}
			retained::replace(&mut self.work_bytes, 0, retained::call_id(key))?;
		}
		let mut signals = Vec::new();
		if new && key.own_id().is_some_and(|id| !self.background.contains(id)) {
			self.answer.clear();
			signals.extend(self.moved_on());
		}
		let call = self.calls.entry(key.clone()).or_insert_with(|| Call {
			fields: Value::Object(Map::from_iter([(
				"toolCallId".to_owned(),
				Value::from(key.id.as_str()),
			)])),
			field_bytes: 0,
			content_bytes: 0,
			terminals: Vec::new(),
			cut: false,
			phase: Phase::Unbegun,
			children: Vec::new(),
		});
		if call.ended() {
			return Ok(signals);
		}
		let previous = call.field_bytes;
		change(call);
		let named = terminals::named(&call.fields);
		if self.separate_audiences {
			retained::replace(&mut self.work_bytes, previous, call.field_bytes)?;
		}
		self.tie(key, named)?;
		let Some(call) = self.calls.get_mut(key) else {
			return Ok(signals);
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
				if !self.waiting.contains(key) {
					self.waiting.push(key.clone());
				}
				false
			}
			_ => true,
		};
		if begins {
			signals.extend(self.begin(key));
		}
		if let (Some(end), Some(call)) = (end, self.calls.get_mut(key)) {
			call.phase = Phase::Ended;
			call.fields = Value::Object(Map::new());
			call.terminals = Vec::new();
			let children = std::mem::take(&mut call.children);
			self.work_bytes -= std::mem::take(&mut call.field_bytes);
			self.forget_terminals(|_, terminal| terminal.held_by(key));
			match end {
				// Each subagent the call handed a task to answers with its result.
				Act::End {
					failed, result, cut, ..
				} if !children.is_empty() => {
					for child in &children {
						let ended = Ended {
							failed,
							result: result.clone(),
							cut,
						};
						signals.extend(self.handed_ended(child, ended)?);
					}
				}
				end => signals.push(key.step(end)),
			}
		}
		Ok(signals)
	}

	/// The steps that begin the call `key`, once: its own, or the step of
	/// each subagent it hands a task to.
	fn begin(&mut self, key: &Key) -> Vec<Signal> {
		self.waiting.retain(|waiting| waiting != key);
		let Some(call) = self
			.calls
			.get_mut(key)
			.filter(|call| matches!(call.phase, Phase::Unbegun | Phase::Announced))
		else {
			return Vec::new();
		};
		call.phase = Phase::Begun;
		let Some(call) = self.calls.get(key) else {
			return Vec::new();
		};
		if let Some(children) = key.own_id().and_then(|_| self.hands_over(&call.fields)) {
			if let Some(call) = self.calls.get_mut(key) {
				call.children.clone_from(&children);
			}
			return children.iter().flat_map(|child| self.open(child)).collect();
		}
		let tool = edited(&call.fields).unwrap_or_else(|| updates::tool(&call.fields));
		vec![key.step(Act::Begin {
			key: key.record(),
			tool,
		})]
	}

	/// The subagents a call of the agent the turn asked hands their tasks to:
	/// those it refers to, when it refers only to subagents with no run in
	/// the turn. A reference says only that the call works on a session, so
	/// a call that refers to a subagent at work or done is a tool like any.
	fn hands_over(&self, fields: &Value) -> Option<Vec<String>> {
		referred(fields, |session| self.unrun(session))
	}
}

#[cfg(test)]
impl Work {
	/// The `_meta` a tool call's updates left it.
	pub(super) fn meta(&self, id: &str) -> Option<Value> {
		self.calls.get(&Key::own(id))?.fields.get("_meta").cloned()
	}

	/// How many terminals the work holds.
	pub(super) fn terminals_held(&self) -> usize {
		self.terminals.len()
	}

	/// The space the work budget holds charged.
	pub(super) fn held_bytes(&self) -> usize {
		self.work_bytes
	}
}
