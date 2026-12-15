//! Which prompt each echo of a published adapter answers. The adapter
//! answers a prompt with the message id it inserted the prompt as, and
//! echoes the prompt as a user message of that id, in either order. An
//! echo ties to a prompt when an answer named its message, or when exactly
//! one prompt waited for its answer as the echo arrived. An echo that comes
//! while several prompts wait is held, with every line after it, until an
//! answer names it or no prompt waits.
//!
//! A prompt that starts work, because none was under way as it went, owns
//! what the adapter writes before its echo. Every line but an echo waits
//! until that prompt is tied or refused, so the work's first steps pass on
//! after the echo that ties them to the prompt, in the order written. The
//! hold ends early past the bound on what waits. It also ends at a request
//! of the adapter's, which belongs to work the agent began by itself,
//! because the adapter echoes the prompt only once that request is answered.
//! Either way the lines held pass on at once in the order written and name
//! no prompt, and the prompt still waits for its echo.
use super::super::plug::{Event, Out};
use crate::bot::harness::{
	acp::{
		bounds::Held,
		rpc::{self, Message, Refusal},
	},
	lines::str_at,
};
use serde_json::Value;
use std::collections::{BTreeMap, VecDeque};

/// The most tied messages the plug remembers, so that a later chunk of one
/// is dropped. A chunk of a message older than these is relayed as the
/// adapter wrote it.
const MAX_TIED: usize = 64;

/// Why the prompts that wait fail when the adapter writes past what the
/// plug holds behind an echo.
fn too_many() -> Refusal {
	Refusal::new(rpc::INTERNAL_ERROR, crate::bot::harness::acp::bounds::TOO_MANY_HELD)
}

#[derive(Default)]
pub(super) struct Echoes {
	/// The prompts the adapter has not answered, by request id: the token
	/// the agent gave each, and whether an echo already tied it.
	sent: BTreeMap<u64, (u64, bool)>,
	/// The prompts answered whose echo has not arrived, by the message id
	/// the answer named.
	named: BTreeMap<String, u64>,
	/// The messages tied most recently, oldest first.
	tied: VecDeque<String>,
	/// The message of the echo held until an answer names it.
	holding: Option<String>,
	/// The token of the prompt that starts work, until its echo ties it or
	/// it no longer waits.
	starting: Option<u64>,
	held: Held,
}

/// What the plug does with an echo.
pub(super) enum Echo {
	/// It tied the prompt of this token, and the agent writes the echo.
	Taken(u64),
	/// It repeats a message already tied.
	Drop,
	/// It ties to no prompt of the plug's, so the client reads it as written.
	Relay,
	/// It waits, with the lines after it, for an answer to name it.
	Hold,
}

impl Echoes {
	/// The prompt of `token` went to the adapter as request `id`, and
	/// `starts` work when none was under way.
	pub(super) fn sent(&mut self, id: u64, token: u64, starts: bool) {
		self.sent.insert(id, (token, false));
		if starts && self.starting.is_none() {
			self.starting = Some(token);
		}
	}

	/// Whether a line waits behind an echo: every line after an echo that
	/// waits for an answer to name it, and every line but an `echo` while a
	/// prompt that starts work waits for its own.
	pub(super) fn holds(&self, echo: bool) -> bool {
		self.holding.is_some() || self.starting.is_some() && !echo
	}

	/// The lines held, to read again, once nothing waits that holds them.
	pub(super) fn released(&mut self) -> Vec<String> {
		if self.starting.is_some_and(|token| !self.awaits_echo(token)) {
			self.starting = None;
		}
		if self.holding.is_some() || self.starting.is_some() {
			return Vec::new();
		}
		self.held.take()
	}

	/// Whether the prompt of `token` waits for its echo.
	fn awaits_echo(&self, token: u64) -> bool {
		self.named.values().any(|named| *named == token) || self.sent.values().any(|sent| *sent == (token, false))
	}

	/// The adapter echoed `message`.
	pub(super) fn echo(&mut self, message: Option<&str>) -> Echo {
		if let Some(message) = message {
			if self.tied.iter().any(|tied| tied == message) {
				return Echo::Drop;
			}
			if let Some(token) = self.named.remove(message) {
				self.tie(message);
				return Echo::Taken(token);
			}
		}
		let mut waiting = self.sent.values_mut().filter(|(_, echoed)| !*echoed);
		match (waiting.next(), waiting.next(), message) {
			(None, _, _) => Echo::Relay,
			(Some((token, echoed)), None, _) => {
				*echoed = true;
				let token = *token;
				if let Some(message) = message {
					self.tie(message);
				}
				Echo::Taken(token)
			}
			(Some(_), Some(_), Some(message)) => {
				self.holding = Some(message.to_owned());
				Echo::Hold
			}
			(Some(_), Some(_), None) => Echo::Relay,
		}
	}

	/// Hold `line`, written after the echo held or before the echo of the
	/// prompt that starts work, and a `request` of the adapter's when it is
	/// one. Behind a prompt that starts work, a request or a line that would
	/// pass the bound ends the hold, as [`Echoes::let_go`] says. Behind an
	/// echo that waits for an answer to name it, a request waits like any
	/// line, and a line past the bound drops the lines held and `line`, because
	/// no prompt they could belong to waits any more. Every prompt that waits
	/// fails, and each request of the adapter's among the dropped lines is
	/// refused by its id, both with the same reason, so nothing waits on a
	/// line no one reads.
	pub(super) fn hold(&mut self, line: &str, request: bool) -> Result<Vec<String>, Out> {
		let starting_only = self.holding.is_none();
		if starting_only && request {
			return Ok(self.let_go(line));
		}
		if self.held.hold(line).is_ok() {
			return Ok(Vec::new());
		}
		if starting_only {
			return Ok(self.let_go(line));
		}
		self.holding = None;
		self.starting = None;
		let refusal = too_many();
		let held = self.held.take();
		let dropped = held.iter().map(String::as_str).chain([line]);
		let refused = dropped.filter_map(|line| match rpc::parse(line) {
			Some(Message::Request { id, .. }) => Some(rpc::refused(&id, &refusal)),
			_ => None,
		});
		Err(Out {
			lines: refused.collect(),
			events: self.abandon(&refusal),
		})
	}

	/// End the hold of the prompt that starts work: the lines held, then
	/// `line`, to read again in the order written. The prompt waits on for
	/// its echo.
	fn let_go(&mut self, line: &str) -> Vec<String> {
		self.starting = None;
		let mut release = self.held.take();
		release.push(line.to_owned());
		release
	}

	/// The adapter answered request `id`. What the answer settles, and the
	/// lines held that nothing holds any more, to read again.
	pub(super) fn answered(&mut self, id: u64, outcome: Result<Value, Refusal>) -> (Vec<Event>, Vec<String>) {
		let mut events = Vec::new();
		if let Some((token, echoed)) = self.sent.remove(&id) {
			match (outcome, echoed) {
				// tolerant: the prompt already joined the work, and the work's
				// own state reports how it ended.
				(_, true) => {}
				(Err(refusal), false) => events.push(Event::Refused(token, refusal)),
				(Ok(answer), false) => match str_at(&answer, "/messageId") {
					Some(message) if self.holding.as_deref() == Some(message) => {
						self.holding = None;
						self.tie(message);
						events.push(Event::Taken(token));
					}
					Some(message) => {
						self.named.insert(message.to_owned(), token);
					}
					None => events.push(Event::Taken(token)),
				},
			}
		}
		if self.holding.is_some() && self.sent.values().all(|(_, echoed)| *echoed) {
			self.holding = None;
		}
		(events, self.released())
	}

	/// Refuse with `refusal` every prompt no echo tied, and forget them. An
	/// echo held for an answer to name it ties to none of them, so a repeat
	/// of it is dropped, and what was held waits for [`Echoes::released`].
	pub(super) fn abandon(&mut self, refusal: &Refusal) -> Vec<Event> {
		self.starting = None;
		if let Some(message) = self.holding.take() {
			self.tie(&message);
		}
		let sent = std::mem::take(&mut self.sent).into_values();
		let waiting = sent.filter(|(_, echoed)| !*echoed).map(|(token, _)| token);
		let named = std::mem::take(&mut self.named).into_values();
		waiting
			.chain(named)
			.map(|token| Event::Refused(token, refusal.clone()))
			.collect()
	}

	fn tie(&mut self, message: &str) {
		if self.tied.len() == MAX_TIED {
			self.tied.pop_front();
		}
		self.tied.push_back(message.to_owned());
	}
}
