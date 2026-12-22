//! Every line that crosses the bot's agent socket, written and read here:
//! the command an agent sends and the outcome it is answered with, the
//! greeting that opens an adapter's session, and what the plug shows the
//! agent and replies to its commands.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::{
	io::{BufRead, Read, Write},
	os::unix::net::UnixStream,
	time::Duration,
};

/// How long a command waits for the plug's result.
pub(super) const RESULT_WAIT: Duration = Duration::from_secs(10);
/// The most bytes of title and text one command carries.
pub(super) const MAX_TEXT_BYTES: usize = 256 * 1024;
/// Why a command with more text is refused.
pub(super) const TOO_LONG: &str =
	"the text is longer than one command carries. Send less, or send a file with bot send";
/// Why a command that must name a turn and names none is refused.
/// The refusal of a line that is no command.
pub(super) const NO_COMMAND: &str = "the bot takes a step, a thought, an answer, or a failure";
pub(super) const NO_ID: &str = "--id names no turn. Use the id the prompt named";
/// The longest line the socket's holder reads: a full command with every
/// byte of its text escaped, and its other members.
pub(super) const MAX_REQUEST_BYTES: usize = 6 * MAX_TEXT_BYTES + 4096;

/// The commands `bot <name>` sends.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Verb {
	Step,
	Thought,
	Answer,
	Fail,
}

impl Verb {
	const ALL: [Self; 4] = [Self::Step, Self::Thought, Self::Answer, Self::Fail];

	pub fn named(name: &str) -> Option<Self> {
		Self::ALL.into_iter().find(|verb| verb.name() == name)
	}

	pub const fn name(self) -> &'static str {
		match self {
			Self::Step => "step",
			Self::Thought => "thought",
			Self::Answer => "answer",
			Self::Fail => "fail",
		}
	}

	/// The flags the verb's command takes.
	pub const fn flags(self) -> &'static [&'static str] {
		match self {
			Self::Step => &["id", "title", "text", "failed"],
			Self::Thought | Self::Answer => &["id", "text"],
			Self::Fail => &["text", "unbegun"],
		}
	}
}

/// One command, as `bot <verb>` sends it and the plug reads it. Every
/// command but a failure names its turn by the id the prompt gave.
#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "verb", rename_all = "lowercase")]
pub(super) enum Command {
	Step {
		id: String,
		title: String,
		#[serde(default)]
		text: String,
		/// Whether the step shows as failed.
		#[serde(default, skip_serializing_if = "std::ops::Not::not")]
		failed: bool,
	},
	Thought {
		id: String,
		text: String,
	},
	Answer {
		id: String,
		text: String,
	},
	Fail {
		/// Why the agent stopped.
		#[serde(default)]
		text: String,
		/// Whether it also ends a turn the agent has not begun.
		#[serde(default, skip_serializing_if = "std::ops::Not::not")]
		unbegun: bool,
	},
}

impl Command {
	/// Whether it carries more title and text than one command may. The
	/// plug holds the limit, and the sender refuses first, because the
	/// listener reads no line that long.
	pub(super) fn too_long(&self) -> bool {
		let bytes = match self {
			Self::Step { title, text, .. } => title.len() + text.len(),
			Self::Thought { text, .. } | Self::Answer { text, .. } | Self::Fail { text, .. } => text.len(),
		};
		bytes > MAX_TEXT_BYTES
	}

	/// The id of the turn it names, which a failure does not.
	pub(super) fn turn(&self) -> Option<&str> {
		match self {
			Self::Step { id, .. } | Self::Thought { id, .. } | Self::Answer { id, .. } => Some(id),
			Self::Fail { .. } => None,
		}
	}

	/// It as the session that numbers it `request` reads it.
	pub(super) fn numbered(&self, request: u64) -> Numbered<'_> {
		Numbered { request, command: self }
	}
}

/// A command with the number its session answers it by.
#[derive(Serialize)]
pub(super) struct Numbered<'a> {
	request: u64,
	#[serde(flatten)]
	command: &'a Command,
}

/// The session key and the prompt number a turn id names. The listener
/// routes by the key, and the plug finds the turn by the number.
pub(super) fn turn_of(id: &str) -> Option<(&str, u64)> {
	let (key, prompt) = id.split_once('.')?;
	Some((key, prompt.parse().ok()?))
}

/// What became of a command. Only `Taken` changed the card or ended the
/// turn. An `Invalid` command that names the open turn still begins it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum Outcome {
	/// It had no turn it may act on.
	Over,
	Taken,
	/// The plug cannot act on it, and why.
	Invalid(String),
	/// The listener had no room for its connection.
	Busy,
}

impl Outcome {
	pub(super) fn json(&self) -> Value {
		match self {
			Self::Over => json!({"over": true}),
			Self::Taken => json!({"taken": true}),
			Self::Invalid(why) => json!({"invalid": why}),
			Self::Busy => json!({"busy": true}),
		}
	}

	/// The outcome an answer names, if it names one.
	pub(super) fn of(answer: &Value) -> Option<Self> {
		let named = |name: &str| answer[name] == json!(true);
		match answer["invalid"].as_str() {
			Some(why) => Some(Self::Invalid(why.to_owned())),
			None if named("taken") => Some(Self::Taken),
			None if named("over") => Some(Self::Over),
			None if named("busy") => Some(Self::Busy),
			None => None,
		}
	}
}

/// The plug's reply to one command.
pub(super) struct Reply {
	/// The number the session gave the command.
	pub(super) request: u64,
	pub(super) outcome: Outcome,
	/// Whether the command ended its turn.
	pub(super) ended: bool,
}

impl Reply {
	/// The line that answers the command `line` carried.
	pub(super) fn to(line: &Value, outcome: &Outcome, ended: bool) -> Value {
		let mut result = outcome.json();
		result["request"] = line["request"].clone();
		if ended {
			result["ended"] = json!(true);
		}
		json!({"result": result})
	}

	pub(super) fn of(line: &Value) -> Option<Self> {
		let result = line.get("result")?;
		Some(Self {
			request: result["request"].as_u64()?,
			outcome: Outcome::of(result)?,
			ended: result["ended"] == json!(true),
		})
	}
}

/// The kind of a line that hands the agent a turn's prompt.
pub(super) const PROMPT: &str = "prompt";
/// The kind of a line that tells the agent a turn ended without its answer.
pub(super) const STOP: &str = "stop";

/// What the agent reads about the turn `id` names.
pub(super) fn shown(kind: &str, id: &str, mut body: Value) -> Value {
	body["kind"] = json!(kind);
	body["id"] = json!(id);
	body
}

/// The line that carries `shown` from the plug to the listener.
pub(super) fn show(shown: Value) -> Value {
	json!({"show": shown})
}

/// What a line from the plug shows the agent, if it shows anything.
pub(super) fn show_of(line: &mut Value) -> Option<&mut Value> {
	line.get_mut("show").filter(|shown| shown.is_object())
}

/// The first line of an adapter's session, with the bot's turn variables.
pub(super) fn hello(environment: Map<String, Value>) -> Value {
	json!({"hello": environment})
}

pub(super) fn hello_of(line: &mut Value) -> Option<&mut Map<String, Value>> {
	line.get_mut("hello")?.as_object_mut()
}

/// The listener's answer to a greeting, which names the session.
pub(super) fn connected(key: &str) -> Value {
	json!({"connected": key})
}

pub(super) fn connected_of(line: &Value) -> Option<&str> {
	line["connected"].as_str()
}

pub(super) fn write_line(mut to: &UnixStream, value: &impl Serialize) -> std::io::Result<()> {
	let mut bytes = serde_json::to_vec(value)?;
	bytes.push(b'\n');
	to.write_all(&bytes)
}

/// A partial last line is never a command, even if it parses as JSON.
pub(super) fn frame(reader: &mut impl BufRead, limit: usize) -> std::io::Result<Option<Value>> {
	let mut bytes = Vec::new();
	let n = reader.take(limit as u64 + 1).read_until(b'\n', &mut bytes)?;
	if n == 0 {
		return Ok(None);
	}
	if n > limit || bytes.last() != Some(&b'\n') {
		return Err(std::io::ErrorKind::InvalidData.into());
	}
	Ok(Some(serde_json::from_slice(&bytes)?))
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn a_partial_or_oversized_frame_is_never_a_command() {
		let command = b"{}\n";
		assert!(frame(&mut &command[..2], 3).is_err());
		assert!(frame(&mut &command[..], 2).is_err());
		assert_eq!(frame(&mut &command[..], 3).unwrap(), Some(json!({})));
	}

	#[test]
	fn each_command_reads_back_under_its_verbs_name() {
		let (id, text) = (|| "k.1".to_owned(), || "words".to_owned());
		let commands = [
			(
				Verb::Step,
				Command::Step {
					id: id(),
					title: "t".into(),
					text: text(),
					failed: true,
				},
			),
			(Verb::Thought, Command::Thought { id: id(), text: text() }),
			(Verb::Answer, Command::Answer { id: id(), text: text() }),
			(
				Verb::Fail,
				Command::Fail {
					text: text(),
					unbegun: true,
				},
			),
		];
		for (verb, command) in commands {
			let line = serde_json::to_value(&command).unwrap();
			assert_eq!(line["verb"], verb.name());
			let read = Command::deserialize(&line).unwrap();
			let numbered = serde_json::to_value(read.numbered(7)).unwrap();
			assert_eq!(numbered["request"], 7);
			assert_eq!(
				serde_json::to_value(Command::deserialize(&numbered).unwrap()).unwrap(),
				line
			);
		}
		assert_eq!(
			serde_json::to_value(Command::Fail {
				text: String::new(),
				unbegun: false
			})
			.unwrap(),
			json!({"verb": "fail", "text": ""})
		);
		assert!(Command::deserialize(&json!({"verb": "attend"})).is_err());
		assert!(Command::deserialize(&json!({"verb": "answer", "text": "no turn"})).is_err());
	}

	#[test]
	fn an_outcome_and_a_reply_read_back_as_they_were_written() {
		for outcome in [
			Outcome::Over,
			Outcome::Taken,
			Outcome::Invalid("why".into()),
			Outcome::Busy,
		] {
			assert_eq!(Outcome::of(&outcome.json()), Some(outcome.clone()));
			let reply = Reply::of(&Reply::to(&json!({"request": 3}), &outcome, true)).unwrap();
			assert!(reply.request == 3 && reply.outcome == outcome && reply.ended);
		}
		assert_eq!(Outcome::of(&json!({})), None);
		assert!(Reply::of(&json!({"result": {"request": 3}})).is_none());
	}
}
