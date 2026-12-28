//! The subagents the session announces, and the one step each shows in a
//! turn. A `subagent_update` announces a child session by its id, which is
//! the only key that says whose work an update is. Its tool calls and
//! terminals stand within the step. Its words, settings, and own subagents
//! are never the turn's. Its state, from its own session or the parent's
//! mirror alike, says whether it still works, and never ends or changes the
//! turn.
//!
//! A child's run in the turn opens when the parent hands it a task, in a new
//! message to it or in a call that refers only to children with no run in
//! the turn, or else at the child's first tool call or terminal. A closed
//! run opens again only for a new task from the parent. [`Subagent::closes`]
//! decides when the run closes. The parent's next words or tool call, or a
//! new task to the child, close it once the child is idle. The end of the
//! call that handed the task closes it unless a report says the child still
//! works. The turn's end closes it when the child is idle, or answered with
//! no report either way.
use super::{AudienceLimit, Key, Work, retained, updates};
use crate::bot::harness::{
	Act, Signal, Step, Tool,
	acp::bounds::runs,
	lines::{self, str_at},
};
use serde_json::Value;

/// A subagent session as its parent describes it, and its run in the turn.
#[derive(Default)]
pub(super) struct Subagent {
	title: Option<String>,
	description: Option<String>,
	/// How its work stands, as its last state report says.
	state: State,
	run: Run,
	/// The id of the last message that handed it a task.
	task_id: Option<String>,
	/// The id of the last message it answered in.
	reply_id: Option<String>,
}

/// What happened that may close a subagent's open run.
#[derive(Clone, Copy)]
enum Moment {
	/// The parent wrote its next words or began its next tool call.
	MovedOn,
	/// The parent handed the subagent a new task.
	NewTask,
	/// The call that handed the subagent its task ended.
	CallEnded,
	/// The turn ended.
	TurnEnded,
}

impl Subagent {
	fn size(&self, id: &str) -> usize {
		let texts = [&self.title, &self.description, &self.task_id, &self.reply_id];
		let run: [&str; 2] = match &self.run {
			Run::Handed { task } => [task, ""],
			Run::Open { answer, ended } => [answer, ended.as_ref().map_or("", |ended| ended.result.as_str())],
			Run::Unshown | Run::Closed => ["", ""],
		};
		retained::subagent(id, texts.into_iter().flatten().map(String::as_str).chain(run))
	}

	/// Apply `change`, and charge `bytes` with the new size. Every change to
	/// what is held of a subagent goes through here, so no caller measures.
	fn change<R>(&mut self, id: &str, bytes: &mut usize, change: impl FnOnce(&mut Self) -> R) -> R {
		let previous = self.size(id);
		let changed = change(self);
		*bytes = *bytes - previous + self.size(id);
		changed
	}

	/// Whether its open run closes at `moment`. A run that is not open has
	/// nothing to close.
	fn closes(&self, moment: Moment) -> bool {
		if !matches!(self.run, Run::Open { .. }) {
			return false;
		}
		match (moment, &self.state) {
			(Moment::MovedOn | Moment::NewTask, state) => matches!(state, State::Idle(_)),
			(Moment::CallEnded, state) => !matches!(state, State::Working),
			(Moment::TurnEnded, State::Unreported) => self.reply_id.is_some(),
			(Moment::TurnEnded, state) => matches!(state, State::Idle(_)),
		}
	}

	/// The id of its message `message`.
	fn id_of(&mut self, message: Message) -> &mut Option<String> {
		match message {
			Message::Task => &mut self.task_id,
			Message::Answer => &mut self.reply_id,
		}
	}

	/// Which of its messages `id` is: its task or its answer.
	fn message(&self, id: &str) -> Option<Message> {
		if self.task_id.as_deref() == Some(id) {
			Some(Message::Task)
		} else if self.reply_id.as_deref() == Some(id) {
			Some(Message::Answer)
		} else {
			None
		}
	}

	/// The text its message `message` adds to while its run collects it:
	/// the task until the step opens, and the answer until it closes.
	fn text_of(&mut self, message: Message) -> Option<&mut String> {
		match (message, &mut self.run) {
			(Message::Task, Run::Handed { task }) => Some(task),
			(Message::Answer, Run::Open { answer, .. }) => Some(answer),
			_ => None,
		}
	}

	/// Whether the bound keeps it: its run in the turn is under way, or its
	/// last state report says it works.
	fn running(&self) -> bool {
		matches!(self.run, Run::Handed { .. } | Run::Open { .. }) || matches!(self.state, State::Working)
	}
}

/// A message between the parent and a subagent.
#[derive(Clone, Copy)]
enum Message {
	/// The parent's, handing the subagent a task.
	Task,
	/// The subagent's, answering it.
	Answer,
}

/// How a subagent's work stands, as a state report of its own session or
/// its parent's mirror last said. Repeated reports change nothing.
#[derive(Default)]
enum State {
	/// No report says, or the last left its activity unconfirmed.
	#[default]
	Unreported,
	Working,
	/// It is idle, and its work stopped as the report says.
	Idle(Stop),
}

enum Stop {
	Answered,
	Cancelled,
	/// It failed, for the reason the report gave.
	Failed(String),
}

/// A subagent's run in the turn. A run that is over holds no text.
#[derive(Default)]
enum Run {
	/// No step of the turn shows its work.
	#[default]
	Unshown,
	/// The parent's message handed it `task`, which streams on until the
	/// adapter writes anything other than that message.
	Handed { task: String },
	/// Its step shows its work. `answer` is what its answer holds, and
	/// `ended` how the call that handed it the task ended while it still
	/// worked.
	Open { answer: String, ended: Option<Ended> },
	/// Its step closed in the turn. Only a new task from the parent opens
	/// another.
	Closed,
}

/// How the call that handed a subagent its task ended.
pub(super) struct Ended {
	pub(super) failed: bool,
	pub(super) result: String,
	pub(super) cut: bool,
}

impl Work {
	/// Whether `session` is a subagent the parent announced.
	pub(in crate::bot::harness::acp::v2) fn knows(&self, session: &str) -> bool {
		self.subagents.contains(session)
	}

	/// Whether the subagent `session` has no step in the turn.
	pub(in crate::bot::harness::acp::v2) fn unrun(&self, session: &str) -> bool {
		self.subagents
			.get(session)
			.is_some_and(|held| matches!(held.run, Run::Unshown | Run::Handed { .. }))
	}

	/// Whether `id` is a message to a subagent or from it.
	pub(super) fn holds_message(&self, id: &str) -> bool {
		self.message_of(id).is_some()
	}

	/// The subagent whose message `id` is, and which message it is.
	fn message_of(&self, id: &str) -> Option<(String, Message)> {
		self.subagents
			.iter()
			.find_map(|(session, held)| Some((session.to_owned(), held.message(id)?)))
	}

	/// A subagent announced, or its description or state patched: a field
	/// the update carries replaces the held one, and `null` clears it. The
	/// session itself is no subagent of its own. At the bound, the oldest
	/// subagent with no run under way is forgotten.
	pub(in crate::bot::harness::acp::v2) fn announced(
		&mut self,
		update: &Value,
		params: &Value,
	) -> Result<(), AudienceLimit> {
		let Some(id) = str_at(update, "/sessionId") else {
			return Ok(());
		};
		if self.prior_subagents.contains(id) || str_at(params, "/sessionId") == Some(id) {
			return Ok(());
		}
		if !self.knows(id) {
			let subagent = Subagent::default();
			let size = subagent.size(id);
			match self.subagents.admit(id, subagent, Subagent::running) {
				Ok(forgotten) => {
					if let Some((gone, held)) = forgotten {
						self.left(&gone, &held);
					}
				}
				// tolerant: a subagent announced while every one held still
				// runs shows no step. A call that refers to it reads as any
				// tool, and its session is unread.
				Err(_) => return Ok(()),
			}
			retained::replace(&mut self.work_bytes, 0, size)?;
		}
		self.describe(id, |subagent| {
			for (field, held) in [
				("title", &mut subagent.title),
				("description", &mut subagent.description),
			] {
				if let Some(value) = update.get(field) {
					*held = value.as_str().map(str::to_owned);
				}
			}
		})?;
		if let Some(state) = update.get("state") {
			self.reported(id, state);
		}
		Ok(())
	}

	/// The state of the subagent `session`, as its own `state_update` or
	/// its parent's mirror reports it. `null` leaves its activity
	/// unconfirmed, and `unknown` leaves what was known.
	fn reported(&mut self, session: &str, state: &Value) {
		let Some(subagent) = self.subagents.get_mut(session) else {
			return;
		};
		subagent.state = match (state.is_null(), runs(Some(state))) {
			(true, _) => State::Unreported,
			(_, Some(true)) => State::Working,
			(_, Some(false)) => State::Idle(match str_at(state, "/stopReason") {
				None | Some("end_turn") => Stop::Answered,
				Some("cancelled") => Stop::Cancelled,
				Some(_) => Stop::Failed(super::super::stopped(state).map(|(_, why)| why).unwrap_or_default()),
			}),
			(_, None) => return,
		};
	}

	/// A message between the parent and a subagent, which its id names. A
	/// message a subagent holds is patched and nothing else, whatever fields
	/// the upsert omits. A new message from the parent hands the subagent a
	/// task, and one from the subagent answers. A message between two
	/// subagents is neither, and one between sessions the parent never
	/// announced reads as any other update.
	pub(super) fn messaged(&mut self, update: &Value, params: &Value) -> Result<Vec<Signal>, AudienceLimit> {
		// tolerant: an upsert with no id names no message to patch or hold,
		// and one whose task or answer a newer one replaced is late.
		let Some(message) = str_at(update, "/messageId").filter(|id| !self.prior_session_messages.contains(*id)) else {
			return Ok(Vec::new());
		};
		let message = message.to_owned();
		// Omitted content leaves the message as it was, and `null` clears it.
		let text = update
			.get("content")
			.map(|content| lines::texts(content.as_array().into_iter().flatten()));
		if let Some((child, which)) = self.message_of(&message) {
			if let Some(text) = text {
				self.describe(&child, |subagent| {
					if let Some(held) = subagent.text_of(which) {
						*held = text;
					}
				})?;
			}
			return Ok(Vec::new());
		}
		let known = |field: &str| str_at(update, field).filter(|id| self.knows(id)).map(str::to_owned);
		let (to, from) = (known("/recipientSessionId"), known("/senderSessionId"));
		match (to, from) {
			(Some(child), None) => self.hand(&child, message, text),
			(None, Some(child)) => {
				self.answered(&child, message, text)?;
				Ok(Vec::new())
			}
			// tolerant: a message between two subagents is neither one's task
			// nor its answer, and the turn shows neither's words.
			(Some(_), Some(_)) => Ok(Vec::new()),
			(None, None) if self.separate_audiences => Ok(Vec::new()),
			(None, None) => Ok(updates::signals(params)),
		}
	}

	/// The parent hands the subagent `child` a new task in its message
	/// `message`, which is the parent's own work, so what it said before is a
	/// draft. A subagent done with its run closes it first. A task to a
	/// subagent still at work joins the step it shows. An idle report from
	/// before the task says nothing of it, so the task starts from none.
	fn hand(&mut self, child: &str, message: String, text: Option<String>) -> Result<Vec<Signal>, AudienceLimit> {
		let mut signals = Vec::new();
		match self.subagents.get(child) {
			Some(held) if held.closes(Moment::NewTask) => signals.extend(self.close(child, None)),
			Some(held) if matches!(held.run, Run::Open { .. }) => {
				self.hold_id(child, Message::Task, message)?;
				return Ok(signals);
			}
			_ => {}
		}
		self.answer.clear();
		self.hold_id(child, Message::Task, message)?;
		self.describe(child, |subagent| {
			if matches!(subagent.state, State::Idle(_)) {
				subagent.state = State::Unreported;
			}
			subagent.run = Run::Handed {
				task: text.unwrap_or_default(),
			};
		})?;
		Ok(signals)
	}

	/// The subagent `child` answers in a new message `message`, which
	/// replaces the answer its open run holds. A run that is not open holds
	/// no answer.
	fn answered(&mut self, child: &str, message: String, text: Option<String>) -> Result<(), AudienceLimit> {
		self.hold_id(child, Message::Answer, message)?;
		self.describe(child, |subagent| {
			if let Some(answer) = subagent.text_of(Message::Answer) {
				*answer = text.unwrap_or_default();
			}
		})
	}

	/// Hold `id` as the subagent `child`'s message `which`. The id it
	/// replaces is remembered as prior until the turn ends, within the prior
	/// budget, so a late upsert or chunk of it is dropped.
	fn hold_id(&mut self, child: &str, which: Message, id: String) -> Result<(), AudienceLimit> {
		let Some(subagent) = self.subagents.get_mut(child) else {
			return Ok(());
		};
		if let Some(replaced) = subagent.id_of(which).as_deref() {
			self.prior_budget.remember(&mut self.prior_session_messages, replaced)?;
		}
		self.describe(child, |subagent| *subagent.id_of(which) = Some(id))
	}

	/// A `session_message_chunk`: text added to the task until the step
	/// opens, or to the answer until it closes.
	pub(super) fn message_chunk(&mut self, update: &Value) -> Result<(), AudienceLimit> {
		let Some(id) = str_at(update, "/messageId") else {
			return Ok(());
		};
		let added = lines::texts(update.get("content"));
		// tolerant: a chunk of a message no subagent holds, because no upsert
		// named it yet or a newer one replaced it, has no task or answer to
		// join. Task text after the step opened has no step to show it in,
		// and answer text before it opened has no step to end with.
		let Some((child, which)) = self.message_of(id) else {
			return Ok(());
		};
		self.describe(&child, |subagent| {
			if let Some(held) = subagent.text_of(which) {
				held.push_str(&added);
			}
		})
	}

	/// The steps one `session/update` of the child `session` says: its tool
	/// calls and terminals, within its step. Its state is its own and says
	/// whether it still works. Any other update of a child, and any update of
	/// a session the parent never announced, says nothing.
	pub(in crate::bot::harness::acp::v2) fn child(
		&mut self,
		session: &str,
		params: &Value,
	) -> Result<Vec<Signal>, AudienceLimit> {
		let Some(update) = params.get("update") else {
			return Ok(Vec::new());
		};
		let Some(subagent) = self.subagents.get(session) else {
			return Ok(Vec::new());
		};
		let kind = str_at(update, "/sessionUpdate");
		let work = matches!(
			kind,
			Some("tool_call_update" | "tool_call_content_chunk" | "terminal_update" | "terminal_output_chunk")
		);
		let (closed, shown) = (
			matches!(subagent.run, Run::Closed),
			matches!(subagent.run, Run::Open { .. }),
		);
		if kind == Some("state_update") {
			self.reported(session, update);
			return Ok(Vec::new());
		}
		// tolerant: work after the step closed, such as a repeated end or a
		// late exit, has no step to stand within.
		if !work || closed {
			return Ok(Vec::new());
		}
		let mut signals = if shown { Vec::new() } else { self.open(session) };
		let owner = Some(session);
		signals.extend(match kind {
			Some("tool_call_update") => self.call_of(update, owner)?,
			Some("tool_call_content_chunk") => self.call_content(update, owner)?,
			Some("terminal_output_chunk") => {
				self.terminal_wrote(update, owner)?;
				Vec::new()
			}
			_ => {
				self.terminal_updated(update, owner)?;
				Vec::new()
			}
		});
		if signals.is_empty() && self.at_work(update, owner) {
			signals.push(Signal::Working);
		}
		Ok(signals)
	}

	/// The one place a run opens: the step that shows the subagent `session`
	/// at work, with the task the parent handed it, unless it has a step in
	/// the turn.
	pub(super) fn open(&mut self, session: &str) -> Vec<Signal> {
		let opened = self.measured(session, |subagent| {
			let task = match &mut subagent.run {
				Run::Unshown => String::new(),
				Run::Handed { task } => std::mem::take(task),
				Run::Open { .. } | Run::Closed => return None,
			};
			subagent.run = Run::Open {
				answer: String::new(),
				ended: None,
			};
			Some(Tool::Agent {
				name: subagent.title.clone(),
				summary: subagent.description.clone(),
				task,
			})
		});
		let Some(Some(tool)) = opened else {
			return Vec::new();
		};
		vec![Signal::Step(Step::of(Act::Begin {
			key: session.to_owned(),
			tool,
		}))]
	}

	/// Open each run a message handed over.
	pub(super) fn open_handed(&mut self) -> Vec<Signal> {
		let handed: Vec<String> = self
			.subagents
			.iter()
			.filter(|(_, held)| matches!(held.run, Run::Handed { .. }))
			.map(|(session, _)| session.to_owned())
			.collect();
		handed.iter().flat_map(|session| self.open(session)).collect()
	}

	/// The one place a run closes: the end of the step showing the subagent
	/// `session`, with the answer it holds, or with the result of the call
	/// that handed it the task when that call `ended`, now or while the
	/// subagent still worked. It fails when the
	/// subagent's stop or that call says so, with the answer as the reason,
	/// or the stop's own reason when there is none. A cancelled subagent ends
	/// as a cancelled tool call does.
	pub(super) fn close(&mut self, session: &str, ended: Option<Ended>) -> Vec<Signal> {
		let closed = self.measured(session, |subagent| {
			if !matches!(subagent.run, Run::Open { .. }) {
				return None;
			}
			let Run::Open { answer, ended: held } = std::mem::replace(&mut subagent.run, Run::Closed) else {
				return None;
			};
			let stopped = match &subagent.state {
				State::Idle(Stop::Failed(why)) => Some(why.as_str()),
				State::Idle(Stop::Cancelled) => Some(""),
				_ => None,
			};
			Some(match ended.or(held) {
				Some(ended) => (ended.failed || stopped.is_some(), ended.result, ended.cut),
				None => {
					let why = stopped.filter(|_| answer.trim().is_empty()).map(str::to_owned);
					(stopped.is_some(), why.unwrap_or(answer), false)
				}
			})
		});
		let Some(Some((failed, result, cut))) = closed else {
			return Vec::new();
		};
		vec![Signal::Step(Step::of(Act::End {
			key: session.to_owned(),
			failed,
			result,
			cut,
		}))]
	}

	/// The parent moved on, and each run that [`Subagent::closes`] then
	/// closes with its answer.
	pub(super) fn moved_on(&mut self) -> Vec<Signal> {
		self.close_at(Moment::MovedOn)
	}

	/// The turn ended, and each run that [`Subagent::closes`] then closes
	/// with its answer. Any other run is left open, and the record says the
	/// bot lost contact with it, because the bot follows it no further.
	pub(super) fn close_settled(&mut self) -> Vec<Signal> {
		let mut signals = self.open_handed();
		signals.extend(self.close_at(Moment::TurnEnded));
		signals
	}

	/// Close each run that closes at `moment`.
	fn close_at(&mut self, moment: Moment) -> Vec<Signal> {
		let open: Vec<String> = self
			.subagents
			.iter()
			.filter(|(_, held)| held.closes(moment))
			.map(|(session, _)| session.to_owned())
			.collect();
		open.iter().flat_map(|session| self.close(session, None)).collect()
	}

	/// The call that handed the subagent `child` its task ended, and its
	/// result is the answer. The run closes as [`Subagent::closes`] says.
	/// Otherwise it holds how the call ended, and closes with it once the
	/// subagent is idle.
	pub(super) fn handed_ended(&mut self, child: &str, ended: Ended) -> Result<Vec<Signal>, AudienceLimit> {
		if self
			.subagents
			.get(child)
			.is_some_and(|held| held.closes(Moment::CallEnded))
		{
			return Ok(self.close(child, Some(ended)));
		}
		self.describe(child, |subagent| {
			if let Run::Open { ended: held, .. } = &mut subagent.run {
				*held = Some(ended);
			}
		})?;
		Ok(Vec::new())
	}

	/// A new turn shows each subagent's next work in a step of its own, and
	/// no message the turn before replaced is late in it.
	pub(super) fn unshow_subagents(&mut self) {
		let bytes = &mut self.work_bytes;
		for (id, subagent) in self.subagents.iter_mut() {
			subagent.change(id, bytes, |subagent| subagent.run = Run::Unshown);
		}
		for id in self.prior_session_messages.drain() {
			self.prior_budget.release(&id);
		}
	}

	/// Forget the subagent `id`, releasing its space and its work's.
	pub(super) fn forget_subagent(&mut self, id: &str) {
		if let Some(subagent) = self.subagents.remove(id) {
			self.left(id, &subagent);
		}
	}

	/// The subagent `id` is no longer held: release its space and forget its
	/// work.
	fn left(&mut self, id: &str, subagent: &Subagent) {
		self.work_bytes -= subagent.size(id);
		self.forget_work_of(id);
	}

	/// Forget the tool calls and terminals of the subagent `id`.
	fn forget_work_of(&mut self, id: &str) {
		let owned = |key: &Key| key.owner.as_deref() == Some(id);
		let separate = self.separate_audiences;
		let mut released = 0;
		self.calls.retain(|key, call| {
			if !owned(key) {
				return true;
			}
			if separate {
				released += retained::call_id(key) + call.field_bytes;
			}
			false
		});
		self.work_bytes -= released;
		self.waiting.retain(|key| !owned(key));
		self.forget_terminals(|key, _| owned(key));
	}

	/// Change what is held of the subagent `id`, which may hold more, and
	/// refuse it past the work budget. Its texts are charged whether or not
	/// audiences are kept apart, because a long-lived agent's subagents would
	/// otherwise hold text without a bound.
	fn describe(&mut self, id: &str, change: impl FnOnce(&mut Subagent)) -> Result<(), AudienceLimit> {
		self.measured(id, change);
		retained::within(self.work_bytes)
	}

	/// Change what is held of the subagent `id`, and charge its new size.
	/// Nothing changes when it is not held.
	fn measured<R>(&mut self, id: &str, change: impl FnOnce(&mut Subagent) -> R) -> Option<R> {
		let subagent = self.subagents.get_mut(id)?;
		Some(subagent.change(id, &mut self.work_bytes, change))
	}
}
