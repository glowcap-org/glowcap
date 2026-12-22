//! What crosses the bot's agent socket, one line of JSON each way: the
//! command an agent sends, and the outcome the plug answers it with.

use serde::{Deserialize, Deserializer, Serialize, Serializer, de::Error as _};
use serde_json::{Value, json};
use std::{
	io::{BufRead, Read, Write},
	os::unix::net::UnixStream,
};

/// The most bytes of title and text one command carries.
pub const MAX_TEXT_BYTES: usize = 256 * 1024;
/// Why a command with more text is refused.
pub(super) const TOO_LONG: &str =
	"the text is longer than one command carries. Send less, or send a file with bot send";
/// Why a command that must name a turn and names none is refused.
pub(super) const NO_ID: &str = "--id names no turn. Use the id the prompt named";
/// The longest line the socket's holder reads: a full command with every
/// byte of its text escaped, and its other members.
pub(super) const MAX_REQUEST_BYTES: usize = 6 * MAX_TEXT_BYTES + 4096;

/// What an attending agent sends the plug.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Verb {
	Step,
	Thought,
	Answer,
	Fail,
}

impl Verb {
	const ALL: [Self; 4] = [Self::Step, Self::Thought, Self::Answer, Self::Fail];

	/// The verb `bot <name>` runs.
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

	/// The flags the verb's command takes. Every verb but a failure names
	/// its turn with `id`.
	pub const fn flags(self) -> &'static [&'static str] {
		match self {
			Self::Step => &["id", "title", "text", "failed"],
			Self::Thought | Self::Answer => &["id", "text"],
			Self::Fail => &["text", "unbegun"],
		}
	}
}

impl Serialize for Verb {
	fn serialize<S: Serializer>(&self, to: S) -> Result<S::Ok, S::Error> {
		to.serialize_str(self.name())
	}
}

impl<'de> Deserialize<'de> for Verb {
	fn deserialize<D: Deserializer<'de>>(from: D) -> Result<Self, D::Error> {
		let name = String::deserialize(from)?;
		Self::named(&name).ok_or_else(|| D::Error::custom("no such verb"))
	}
}

/// One command, as `bot <verb>` sends it and the plug reads it.
#[derive(Debug, Serialize, Deserialize)]
pub struct Command {
	pub verb: Verb,
	/// The turn it names, as the prompt line gave it.
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub id: Option<String>,
	#[serde(default)]
	pub text: String,
	#[serde(default, skip_serializing_if = "String::is_empty")]
	pub title: String,
	/// Whether a step shows as failed.
	#[serde(default, skip_serializing_if = "std::ops::Not::not")]
	pub failed: bool,
	/// Whether a failure also ends a turn the agent has not begun.
	#[serde(default, skip_serializing_if = "std::ops::Not::not")]
	pub unbegun: bool,
}

/// The session key and the prompt number a turn id names. The listener
/// routes by the key, and the plug finds the turn by the number.
pub(super) fn turn_of(id: &str) -> Option<(&str, u64)> {
	let (key, prompt) = id.split_once('.')?;
	Some((key, prompt.parse().ok()?))
}

/// What became of a command. Only `Taken` had an effect.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Outcome {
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

	/// How much one session's result for a command sent to several needs
	/// the sender's attention. A result that never came outranks every
	/// other, because that session may have taken the command.
	pub(super) fn weight(heard: Option<&Self>) -> u8 {
		match heard {
			Some(Self::Over) => 0,
			Some(Self::Taken) => 1,
			Some(Self::Invalid(_) | Self::Busy) => 2,
			None => 3,
		}
	}
}

pub(super) fn write_line(mut to: &UnixStream, value: &Value) -> std::io::Result<()> {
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
	fn a_command_and_an_outcome_read_back_as_they_were_written() {
		let command = Command {
			verb: Verb::Fail,
			id: None,
			text: String::new(),
			title: String::new(),
			failed: false,
			unbegun: true,
		};
		let line = serde_json::to_value(&command).unwrap();
		assert_eq!(line, json!({"verb": "fail", "text": "", "unbegun": true}));
		assert!(Command::deserialize(&line).unwrap().unbegun);
		assert!(Command::deserialize(&json!({"verb": "attend"})).is_err());
		for outcome in [
			Outcome::Over,
			Outcome::Taken,
			Outcome::Invalid("why".into()),
			Outcome::Busy,
		] {
			assert_eq!(Outcome::of(&outcome.json()), Some(outcome));
		}
		assert_eq!(Outcome::of(&json!({})), None);
	}
}
