//! The exchange of a harness that reads named messages on its input while it
//! works and names each one back as it takes and answers it.
use super::{Exchange, Harness, Signal};

/// Encodes one message for a working harness's standard input, as a whole
/// line. `id` names the message, and the harness names it back when it takes
/// the message ([`Signal::Taken`]) or has answered it ([`Signal::Answered`]).
pub type Say = fn(id: &str, text: &str) -> String;

/// Messages written to a harness, each held until the harness answers it.
pub struct Messages {
	/// Lines the harness reads before the first message.
	opening: &'static str,
	say: Say,
	/// The messages written that the harness has not answered.
	unanswered: Vec<Said>,
}

/// One message written to the harness.
struct Said {
	id: String,
	/// Whether the harness has taken it.
	taken: bool,
}

impl Messages {
	pub fn new(opening: &'static str, say: Say) -> Self {
		Self {
			opening,
			say,
			unanswered: Vec::new(),
		}
	}
}

impl Exchange for Messages {
	fn open(&mut self, id: &str, prompt: &str) -> Vec<String> {
		let opening = Some(self.opening)
			.filter(|opening| !opening.is_empty())
			.map(str::to_owned);
		opening.into_iter().chain(self.say(id, prompt)).collect()
	}

	fn say(&mut self, id: &str, text: &str) -> Vec<String> {
		self.unanswered.push(Said {
			id: id.to_owned(),
			taken: false,
		});
		vec![(self.say)(id, text)]
	}

	/// A message the harness answers by naming none was answered only if it
	/// had taken it, so one written as it finished stays unanswered.
	fn read(&mut self, harness: &dyn Harness, line: &str) -> Vec<Signal> {
		let signals = harness.read(line);
		for signal in &signals {
			match signal {
				Signal::Taken(id) => {
					if let Some(said) = self.unanswered.iter_mut().find(|said| &said.id == id) {
						said.taken = true;
					}
				}
				Signal::Answered(Some(ids)) => self.unanswered.retain(|said| !ids.contains(&said.id)),
				Signal::Answered(None) => self.unanswered.retain(|said| !said.taken),
				Signal::Session(_)
				| Signal::Step(_)
				| Signal::Final(_)
				| Signal::Failure(..)
				| Signal::ResumeMissing { .. }
				| Signal::Thread(_)
				| Signal::SetAnswer { .. } => {}
			}
		}
		signals
	}

	fn settled(&self) -> bool {
		self.unanswered.is_empty()
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::bot::harness::{FailureKind, Invocation, Turn};
	use std::ffi::OsString;

	/// A harness whose output lines name the signal they stand for.
	struct Named;

	impl Harness for Named {
		fn name(&self) -> &'static str {
			"named"
		}
		fn program(&self) -> OsString {
			"named".into()
		}
		fn invocation(&self, _turn: &Turn<'_>) -> Invocation {
			unreachable!("the exchange never asks for an invocation")
		}
		fn read(&self, line: &str) -> Vec<Signal> {
			match line.split_once(' ') {
				Some(("taken", id)) => vec![Signal::Taken(id.into())],
				Some(("answered", "all")) => vec![Signal::Answered(None)],
				Some(("answered", id)) => vec![Signal::Answered(Some(vec![id.into()]))],
				_ => Vec::new(),
			}
		}
		fn exit(&self, _code: Option<i32>, _stderr_tail: &str) -> Option<(FailureKind, String)> {
			None
		}
	}

	fn said(id: &str, text: &str) -> String {
		format!("{id}:{text}\n")
	}

	#[test]
	fn the_opening_comes_before_the_prompt_and_an_empty_one_writes_nothing() {
		assert_eq!(
			Messages::new("hello\n", said).open("m1", "ask"),
			["hello\n", "m1:ask\n"]
		);
		assert_eq!(Messages::new("", said).open("m1", "ask"), ["m1:ask\n"]);
	}

	#[test]
	fn a_message_written_as_the_harness_finished_stays_to_be_answered() {
		let mut messages = Messages::new("", said);
		messages.open("m1", "ask");
		messages.read(&Named, "taken m1");
		messages.say("m2", "more");
		messages.read(&Named, "answered all");
		assert!(!messages.settled());
		messages.read(&Named, "answered m2");
		assert!(messages.settled());
	}
}
