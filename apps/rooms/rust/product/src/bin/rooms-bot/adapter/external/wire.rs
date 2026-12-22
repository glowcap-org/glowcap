//! Every line that crosses the bot's agent socket, each a type that both
//! ends write and read: the command an agent sends and the outcome it is
//! answered with, the greeting that opens an adapter's session, and what
//! the plug shows the agent and replies to its commands.

use crate::bot::harness::FailureKind;
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use std::{
	collections::BTreeMap,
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
	"the text is longer than the 256 KiB one command carries. Send less, or send a file with bot send";
/// The refusal of a line that is no command.
pub(super) const NO_COMMAND: &str = "the bot takes a step, a thought, an answer, or a failure";
/// Why a command that must name a turn and names none is refused.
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
			Self::Fail => &["id", "text", "unbegun", "kind"],
		}
	}
}

/// One command, as `bot <verb>` sends it and the plug reads it. Only a
/// session-wide failure omits the id the prompt gave.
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
	// A distinct verb prevents an older listener from interpreting a
	// prompt-specific failure as a broadcast.
	FailPrompt {
		id: String,
		text: String,
		kind: Option<FailureKind>,
	},
	Fail {
		/// Why the agent stopped.
		#[serde(default)]
		text: String,
		/// Whether it also ends a turn the agent has not begun.
		#[serde(default, skip_serializing_if = "std::ops::Not::not")]
		unbegun: bool,
		/// How the agent failed, when it knows. A failure that names none
		/// is a crash.
		#[serde(default, skip_serializing_if = "Option::is_none")]
		kind: Option<FailureKind>,
	},
}

impl Command {
	/// Whether it carries more title and text than one command may. The
	/// plug holds the limit, and the sender refuses first, because the
	/// listener reads no line that long.
	pub(super) fn too_long(&self) -> bool {
		let bytes = match self {
			Self::Step { title, text, .. } => title.len() + text.len(),
			Self::Thought { text, .. }
			| Self::Answer { text, .. }
			| Self::FailPrompt { text, .. }
			| Self::Fail { text, .. } => text.len(),
		};
		bytes > MAX_TEXT_BYTES
	}

	/// The prompt id, or none for a session-wide failure.
	pub(super) fn turn(&self) -> Option<&str> {
		match self {
			Self::Step { id, .. }
			| Self::Thought { id, .. }
			| Self::Answer { id, .. }
			| Self::FailPrompt { id, .. } => Some(id),
			Self::Fail { .. } => None,
		}
	}
}

/// A command with the number its session answers it by. The listener writes
/// one it borrows, and the plug reads one it owns.
#[derive(Debug, Serialize, Deserialize)]
pub(super) struct Numbered<C> {
	pub(super) request: u64,
	pub(super) command: C,
}

/// The session key and the prompt number a turn id names. The listener
/// routes by the key, and the plug finds the turn by the number.
pub(super) fn turn_of(id: &str) -> Option<(&str, u64)> {
	let (key, prompt) = id.split_once('.')?;
	Some((key, prompt.parse().ok()?))
}

/// What became of a command. Only `Taken` changed the card or ended the
/// turn. An `Invalid` command that names the open turn still begins it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum Outcome {
	/// It had no turn it may act on.
	Over,
	Taken,
	/// The plug cannot act on it, and why.
	Invalid(String),
	/// The listener had no room for its connection.
	Busy,
}

/// The plug's reply to one command.
#[derive(Debug, Serialize, Deserialize)]
pub(super) struct Reply {
	/// The number the session gave the command.
	pub(super) request: u64,
	pub(super) outcome: Outcome,
	/// Whether the command ended its turn.
	#[serde(default, skip_serializing_if = "std::ops::Not::not")]
	pub(super) ended: bool,
}

/// The bot's turn variables, by name.
pub(super) type Environment = BTreeMap<String, String>;

/// What the plug shows the agent about a turn, which `bot attend` prints
/// as one line.
#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub(super) enum Shown {
	/// A prompt of the turn `id` names.
	Prompt {
		id: String,
		text: String,
		/// Whether it joins a turn the agent is already working on.
		joins: bool,
		/// The session's instructions, with its first prompt.
		#[serde(default, skip_serializing_if = "Option::is_none")]
		instructions: Option<String>,
		/// The listener fills this from the session's greeting.
		#[serde(default)]
		env: Environment,
	},
	/// The turn ended without the agent's answer.
	Stop { id: String },
}

/// A line `bot attend` reads from a connection. A command is the only line
/// of its connection, and a greeting opens an adapter's session, which then
/// sends what it shows the agent and its reply to each command.
#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum Line {
	Command(Command),
	Hello(Environment),
	Show(Shown),
	Reply(Reply),
}

/// The listener's answer to a greeting, which names the session.
#[derive(Debug, Serialize, Deserialize)]
pub(super) struct Connected {
	pub(super) key: String,
}

pub(super) fn write_line(mut to: &UnixStream, value: &impl Serialize) -> std::io::Result<()> {
	let mut bytes = serde_json::to_vec(value)?;
	bytes.push(b'\n');
	to.write_all(&bytes)
}

/// The next line, or none at the end. A partial last line is never a
/// command, even if it parses as JSON, and a line that is not a `T` is
/// invalid data.
pub(super) fn frame<T: DeserializeOwned>(reader: &mut impl BufRead, limit: usize) -> std::io::Result<Option<T>> {
	let mut bytes = Vec::new();
	let n = reader.take(limit as u64 + 1).read_until(b'\n', &mut bytes)?;
	if n == 0 {
		return Ok(None);
	}
	if n > limit || bytes.last() != Some(&b'\n') {
		return Err(std::io::ErrorKind::InvalidData.into());
	}
	let line =
		serde_json::from_slice(&bytes).map_err(|error| std::io::Error::new(std::io::ErrorKind::InvalidData, error))?;
	Ok(Some(line))
}

#[cfg(test)]
mod tests;
