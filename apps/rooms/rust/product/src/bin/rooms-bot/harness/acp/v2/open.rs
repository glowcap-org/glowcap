use super::{Client, Exchanged, Session, audience::ORIGIN_PROMPT, lines, run};
use serde_json::Value;
use std::collections::{BTreeSet, VecDeque};

/// An open session, and where each prompt of the turn stands. A prompt joins
/// the work under way where the adapter echoes its message, because the echo
/// and the work's `idle` share one stream of updates. The adapter's answer
/// to a prompt names that message, and it may come before or after the echo,
/// so a prompt is matched to its work by message id. An adapter that
/// never echoes leaves the run owed until its deadline.
/// The agent may write a user message of its own. A shared session waits to
/// match each candidate echo to the insertion reply. A turn that was
/// cancelled or failed owns nothing it sends after, so the prompts it left
/// are dropped as the adapter answers them.
pub(super) struct Open {
	pub(super) session: Session,
	/// Whether the agent last reported foreground work under way.
	pub(super) busy: bool,
	/// The prompts sent and not yet answered, by request id.
	pub(super) inserting: BTreeSet<u64>,
	/// The prompts answered whose echo has not been read, by message id.
	pub(super) unechoed: BTreeSet<String>,
	/// The messages of this run echoed into the work under way.
	pub(super) echoed: BTreeSet<String>,
	/// Echoed messages whose exact IDs were acknowledged.
	confirmed: BTreeSet<String>,
	/// The messages of this turn whose work ended, or which it dropped.
	pub(super) finished: BTreeSet<String>,
	/// The messages earlier turns dropped before their echo was read, oldest
	/// first. A late echo of one belongs to no turn.
	pub(super) abandoned: VecDeque<String>,
	/// Whether the turn was cancelled or failed.
	pub(super) dropped: bool,
	/// A shared turn shows at most one notice about an unscoped interaction.
	pub(super) warned_unscoped: bool,
	deferred: Deferred,
}

/// The most dropped messages a thread remembers. Each Stop leaves at most the
/// few prompts of its turn, and an adapter echoes a message soon after it
/// answers it, so an older one is past echoing.
const MAX_ABANDONED: usize = 32;

/// Updates after a candidate echo can include the whole answer before the
/// adapter acknowledges insertion. Bound the raw bytes and the line count.
const MAX_DEFERRED_BYTES: usize = 2 * crate::bot::runner::MAX_LINE_BYTES;
const MAX_DEFERRED_LINES: usize = 4096;

#[derive(Default)]
struct Deferred {
	lines: Vec<String>,
	echoes: BTreeSet<String>,
	requests: BTreeSet<String>,
	bytes: usize,
}

impl Open {
	pub(super) fn new(session: Session, busy: bool) -> Self {
		Self {
			session,
			busy,
			inserting: BTreeSet::new(),
			unechoed: BTreeSet::new(),
			echoed: BTreeSet::new(),
			confirmed: BTreeSet::new(),
			finished: BTreeSet::new(),
			abandoned: VecDeque::new(),
			dropped: false,
			warned_unscoped: false,
			deferred: Deferred::default(),
		}
	}

	/// Remember `message` as dropped, so its late echo joins nothing.
	pub(super) fn abandon(&mut self, message: String) {
		if self.abandoned.len() == MAX_ABANDONED {
			self.abandoned.pop_front();
		}
		self.abandoned.push_back(message);
	}

	/// Whether a prompt of this run waits for work to end.
	pub(super) fn owed(&self) -> bool {
		!self.inserting.is_empty() || !self.unechoed.is_empty() || !self.echoed.is_empty()
	}

	/// Whether a prompt of this run joined the work under way.
	pub(super) fn joined_work(&self) -> bool {
		!self.echoed.is_empty()
	}

	pub(super) fn confirmed_prompt(&self, message: &str) -> bool {
		!self.dropped && self.confirmed.contains(message)
	}

	pub(super) fn foreground_is_unrelated(&self) -> bool {
		self.busy && !self.owed()
	}

	/// No work is under way or owed, so a prompt starts new work.
	pub(super) fn quiet(&self) -> bool {
		!self.busy && !self.owed()
	}

	/// The prompt the adapter answered with `message` is inserted. Its echo
	/// may already have been read, and its work may already have ended.
	pub(super) fn answered(&mut self, message: &str) {
		if self.dropped {
			self.abandon(message.to_owned());
			return;
		}
		if self.echoed.contains(message) {
			self.confirmed.insert(message.to_owned());
		} else if !self.finished.contains(message) {
			self.unechoed.insert(message.to_owned());
		}
	}

	/// The adapter echoed `message`. Whether this is where the run's prompts
	/// first joined the work under way, so that what the work said before was
	/// not said to them. The echo marks that place whether the adapter answered
	/// the prompt before it or after.
	pub(super) fn note_echo(&mut self, message: &str, allow_unanswered: bool) -> bool {
		if let Some(at) = self.abandoned.iter().position(|dropped| dropped == message) {
			self.abandoned.remove(at);
			return false;
		}
		let answered = self.unechoed.remove(message);
		let ours = answered || allow_unanswered && !self.inserting.is_empty();
		if !ours || self.dropped || self.finished.contains(message) {
			return false;
		}
		let first = self.echoed.is_empty();
		self.echoed.insert(message.to_owned());
		if answered {
			self.confirmed.insert(message.to_owned());
		}
		first
	}

	/// Hold the updates and requests after an unconfirmed echo. An insertion
	/// response and unrelated RPC replies can still pass through.
	pub(super) fn defer_audience(&mut self, line: &str, frame: &Value) -> Result<bool, ()> {
		let method = frame.get("method").and_then(Value::as_str);
		let echo = match method {
			Some("session/update")
				if frame.pointer("/params/sessionId").and_then(Value::as_str) == Some(self.session.id.as_str()) =>
			{
				let update = &frame["params"]["update"];
				match update.get("sessionUpdate").and_then(Value::as_str) {
					Some("user_message" | "user_message_chunk") => update.get("messageId").and_then(Value::as_str),
					_ => None,
				}
			}
			Some("session/request_permission" | "elicitation/create") => {
				// A root request with an explicit origin can be placed once
				// the adapter acknowledges that candidate echo. A child's
				// session needs a current announcement first.
				let params = &frame["params"];
				let candidate = params.pointer(ORIGIN_PROMPT).and_then(Value::as_str);
				if params["sessionId"].as_str() != Some(self.session.id.as_str())
					|| !candidate.is_some_and(|id| self.deferred.echoes.contains(id))
				{
					return Ok(false);
				}
				None
			}
			Some("$/cancel_request") => {
				if !self
					.deferred
					.requests
					.contains(&frame["params"]["requestId"].to_string())
				{
					return Ok(false);
				}
				None
			}
			_ => return Ok(false),
		};
		if self.deferred.lines.is_empty()
			&& (self.dropped
				|| self.inserting.is_empty()
				|| echo.is_none_or(|id| {
					self.unechoed.contains(id)
						|| self.echoed.contains(id)
						|| self.finished.contains(id)
						|| self.abandoned.iter().any(|old| old == id)
				})) {
			return Ok(false);
		}
		let bytes = self.deferred.bytes.saturating_add(line.len());
		if bytes > MAX_DEFERRED_BYTES || self.deferred.lines.len() >= MAX_DEFERRED_LINES {
			return Err(());
		}
		self.deferred.bytes = bytes;
		self.deferred.lines.push(line.to_owned());
		if matches!(method, Some("session/request_permission" | "elicitation/create"))
			&& let Some(id) = frame.get("id")
		{
			self.deferred.requests.insert(id.to_string());
		}
		if let Some(id) = echo {
			self.deferred.echoes.insert(id.to_owned());
		}
		Ok(true)
	}

	/// The insertion reply identifies any buffered echo that belongs to this
	/// turn. Shared sessions send one insertion request at a time.
	pub(super) fn ready_to_replay(&self) -> bool {
		self.has_deferred() && (self.dropped || self.inserting.is_empty())
	}

	pub(super) fn has_deferred(&self) -> bool {
		!self.deferred.lines.is_empty()
	}

	pub(super) fn deferred(&mut self) -> Vec<String> {
		std::mem::take(&mut self.deferred).lines
	}

	/// The work under way ended, with every message echoed into it. A prompt
	/// answered and not yet echoed joins later work.
	pub(super) fn ended(&mut self) {
		self.busy = false;
		self.finished.append(&mut self.echoed);
		self.confirmed.clear();
	}

	/// The turn ends here. Prompts answered and not yet echoed are dropped,
	/// and so are those still being inserted once the adapter answers them.
	/// Whether the adapter has anything of the turn left to cancel.
	pub(super) fn drop_turn(&mut self, separate_audience: bool) -> bool {
		let running = self.owed() || self.busy && !separate_audience;
		self.dropped = true;
		for message in std::mem::take(&mut self.unechoed) {
			self.abandon(message);
		}
		running
	}

	/// A new turn starts on the session.
	pub(super) fn next_turn(&mut self) {
		self.dropped = false;
		self.finished.clear();
		self.warned_unscoped = false;
	}
}

impl Client {
	/// An edit that waits for its diff begins before anything else the
	/// adapter wrote after it.
	pub(super) fn read_now(&mut self, line: &str, parsed: Option<Value>) -> Exchanged {
		let before = parsed
			.as_ref()
			.map(|message| self.work.before(message))
			.unwrap_or_default();
		let mut out = run::read(self, line, parsed);
		out.signals.splice(0..0, before);
		out
	}

	pub(super) fn replay(&mut self, deferred: Vec<String>, out: &mut Exchanged) {
		for line in deferred {
			let read = self.read_now(&line, lines::parse(&line));
			out.lines.extend(read.lines);
			out.signals.extend(read.signals);
		}
	}
}
