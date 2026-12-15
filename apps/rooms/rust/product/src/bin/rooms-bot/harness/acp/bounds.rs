//! How much of an adapter's output the bot holds where both its client and
//! its own adapter hold the same thing: the lines held back behind an echo
//! no prompt is tied to yet, what a harness reports before its session
//! opens, the subagents a session announced, and the terminals its work
//! holds.
use serde_json::Value;
use std::collections::VecDeque;

/// The most subagents a session announces that the bot remembers.
pub(crate) const MAX_SUBAGENTS: usize = 256;

/// The subagents a session announced that the bot remembers, oldest first,
/// with what it holds of each. It holds no more than [`MAX_SUBAGENTS`]: a
/// new one forgets the oldest whose run is over, and is refused while every
/// one it holds still runs. A session lives as long as its agent, so a
/// bound that only refused would stop showing subagents for good.
///
/// The relay and the client each hold the children the session itself
/// announces, and neither admits a child's own subagent. The relay knows only
/// each child's last state report, and keeps a child whose report [`runs`]
/// says runs. The client keeps that child too, and also one whose step in
/// the turn is under way. A child the client refuses shows no step: a call
/// that refers to it reads as any tool, and its session is unread.
pub(crate) struct Children<V> {
	held: VecDeque<(String, V)>,
}

impl<V> Default for Children<V> {
	fn default() -> Self {
		Self { held: VecDeque::new() }
	}
}

impl<V> Children<V> {
	pub(crate) fn get(&self, id: &str) -> Option<&V> {
		self.held.iter().find(|(held, _)| held == id).map(|(_, value)| value)
	}

	pub(crate) fn get_mut(&mut self, id: &str) -> Option<&mut V> {
		self.held
			.iter_mut()
			.find(|(held, _)| held == id)
			.map(|(_, value)| value)
	}

	pub(crate) fn contains(&self, id: &str) -> bool {
		self.get(id).is_some()
	}

	/// Remember `id` with `value`, unless it is held. At the bound the oldest
	/// child `running` says has no run under way is forgotten and returned.
	/// When every child held is running, `value` is refused back.
	pub(crate) fn admit(&mut self, id: &str, value: V, running: impl Fn(&V) -> bool) -> Result<Option<(String, V)>, V> {
		if self.contains(id) {
			return Ok(None);
		}
		let mut forgotten = None;
		if self.held.len() >= MAX_SUBAGENTS {
			let Some(place) = self.held.iter().position(|(_, held)| !running(held)) else {
				return Err(value);
			};
			forgotten = self.held.remove(place);
		}
		self.held.push_back((id.to_owned(), value));
		Ok(forgotten)
	}

	pub(crate) fn remove(&mut self, id: &str) -> Option<V> {
		let place = self.held.iter().position(|(held, _)| held == id)?;
		self.held.remove(place).map(|(_, value)| value)
	}

	pub(crate) fn clear(&mut self) {
		self.held.clear();
	}

	pub(crate) fn ids(&self) -> impl Iterator<Item = &str> {
		self.held.iter().map(|(id, _)| id.as_str())
	}

	pub(crate) fn iter(&self) -> impl Iterator<Item = (&str, &V)> {
		self.held.iter().map(|(id, value)| (id.as_str(), value))
	}

	pub(crate) fn iter_mut(&mut self) -> impl Iterator<Item = (&str, &mut V)> {
		self.held.iter_mut().map(|(id, value)| (id.as_str(), value))
	}
}

/// Whether the state report `state` says a child's work runs: `running`
/// and `requires_action` say it does, and `idle` says it does not. A cleared
/// report, `null`, no longer says it runs. Any other report, `unknown` among
/// them, leaves what was known.
pub(crate) fn runs(state: Option<&Value>) -> Option<bool> {
	if state.is_some_and(Value::is_null) {
		return Some(false);
	}
	match state.and_then(|state| state.get("state")).and_then(Value::as_str) {
		Some("running" | "requires_action") => Some(true),
		Some("idle") => Some(false),
		_ => None,
	}
}

/// The most terminals a session's work holds at once: those its tool calls
/// run and those that wrote before any call named them.
pub(crate) const MAX_TERMINALS: usize = 256;

/// Updates after a candidate echo can include the whole answer before the
/// adapter acknowledges insertion, and a resumed session can report its
/// history before it opens. Bound the raw bytes and the line count.
pub(crate) const MAX_HELD_BYTES: usize = 2 * crate::bot::runner::MAX_LINE_BYTES;
pub(crate) const MAX_HELD_LINES: usize = 4096;

/// Why a run fails when the adapter writes past what [`Held`] keeps.
pub(crate) const TOO_MANY_HELD: &str = "too many updates before the adapter confirmed the prompt";

/// The lines an adapter wrote after an echo no prompt is tied to yet, in the
/// order written, until the adapter's answer to a prompt ties it.
#[derive(Default)]
pub(crate) struct Held {
	lines: Vec<String>,
	bytes: usize,
}

impl Held {
	/// Hold `line`, or refuse it with [`TOO_MANY_HELD`] when it would pass the
	/// bound, which leaves what is held as it was.
	pub(crate) fn hold(&mut self, line: &str) -> Result<(), &'static str> {
		let bytes = self.bytes.saturating_add(line.len());
		if bytes > MAX_HELD_BYTES || self.lines.len() >= MAX_HELD_LINES {
			return Err(TOO_MANY_HELD);
		}
		self.bytes = bytes;
		self.lines.push(line.to_owned());
		Ok(())
	}

	pub(crate) fn is_empty(&self) -> bool {
		self.lines.is_empty()
	}

	/// What is held, oldest first, which leaves nothing held.
	pub(crate) fn take(&mut self) -> Vec<String> {
		std::mem::take(self).lines
	}
}
