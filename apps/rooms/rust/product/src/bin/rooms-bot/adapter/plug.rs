//! What a plug is: the part of the adapter that speaks one harness. The
//! adapter's agent hands a plug what its client asked, and the plug answers
//! with lines for the harness and events in ACP's terms. A plug does no I/O:
//! the agent writes the events to the client, and the adapter's loop runs
//! the harness and carries the lines both ways.
use crate::bot::harness::{Prepare, Skipped, acp::rpc::Refusal};
use serde_json::Value;
use std::{borrow::Cow, ffi::OsString, path::PathBuf};

/// The most of the harness's requests that wait for the client's answer. A
/// plug refuses a request past them at once, by its id.
pub const MAX_ASKS: usize = 256;

/// Why a session given MCP servers is refused by a run that starts none.
pub const NO_SERVERS: &str = "the adapter starts no MCP servers";

/// The session the client asked to open.
pub struct Open {
	/// The working directory the session runs in.
	pub cwd: PathBuf,
	/// The instructions the client gives every turn of the session.
	pub system: Option<System>,
	/// The session to continue, or none for a new one.
	pub resume: Option<String>,
	/// The `mcpServers` the client's request gave the session, `[]` when it
	/// gave none.
	pub servers: Value,
	/// The `capabilities` the client's `initialize` named, `{}` when it named
	/// none.
	pub client: Value,
}

/// A session's instructions, and whether they replace the harness's own.
#[derive(Clone, Debug, PartialEq)]
pub struct System {
	pub text: String,
	pub mode: SystemMode,
}

/// ACP's `systemPrompt.mode`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum SystemMode {
	/// After the harness's own instructions.
	Append,
	/// In place of them.
	Override,
}

/// How to start the harness for a session: its process, the variables it
/// runs with beside the adapter's own, the directory work it needs first,
/// and the lines it reads first.
#[derive(Debug)]
pub struct Start {
	pub program: OsString,
	pub args: Vec<OsString>,
	pub cwd: PathBuf,
	pub env: Vec<(OsString, OsString)>,
	pub prepare: Vec<Prepare>,
	pub lines: Vec<String>,
}

/// Why the harness's work stopped.
#[derive(Debug, PartialEq)]
pub enum Stop {
	/// It finished the turn.
	EndTurn,
	/// The client cancelled it.
	Cancelled,
	/// It failed.
	Failed(Refusal),
}

/// What the harness did, in ACP's terms. A prompt and a setting change are
/// named by the token the agent gave the plug.
#[derive(Debug, PartialEq)]
pub enum Event {
	/// The session opened as `session`, with these settings as ACP's
	/// `configOptions`, and with the commands it offers as ACP's
	/// `availableCommands` when the harness names them as it opens.
	Opened {
		session: String,
		options: Value,
		commands: Option<Value>,
	},
	/// The session did not open.
	NotOpened(Refusal),
	/// The session's settings changed to these.
	Options(Value),
	/// A `session/update`'s `update`, which the agent sends with the
	/// session's id.
	Update(Value),
	/// A `state_update` the harness wrote, which the agent sends as written.
	State(Value),
	/// An update of the child session `session`, which the harness announced
	/// with a `subagent_update`, and which the agent sends with that id.
	ChildUpdate { session: String, update: Value },
	/// The harness took the prompt, which joins its work.
	Taken(u64),
	/// The harness refused the prompt before taking it.
	Refused(u64, Refusal),
	/// The harness began work.
	Working,
	/// The harness's work ended.
	Idle(Stop),
	/// The harness asks the client `method` with `params`, which the agent
	/// sends with the session's id when they name none. The client's answer
	/// comes back to [`Plug::answer`] under `key`.
	Ask {
		key: String,
		method: Cow<'static, str>,
		params: Value,
	},
	/// The harness withdrew the question it asked under `key`, so the client
	/// stops waiting on it.
	Withdrawn(String),
	/// A setting change ended: the settings it left, or why it failed.
	Settled(u64, Result<Value, Refusal>),
}

/// What a plug answers: events for the client and lines for the harness.
#[derive(Debug, Default, PartialEq)]
pub struct Out {
	pub events: Vec<Event>,
	pub lines: Vec<String>,
}

impl Out {
	pub fn lines(lines: impl IntoIterator<Item = String>) -> Self {
		Self {
			events: Vec::new(),
			lines: lines.into_iter().collect(),
		}
	}

	pub fn events(events: impl IntoIterator<Item = Event>) -> Self {
		Self {
			events: events.into_iter().collect(),
			lines: Vec::new(),
		}
	}

	/// This, then what `then` holds.
	pub fn extend(&mut self, then: Out) {
		self.events.extend(then.events);
		self.lines.extend(then.lines);
	}
}

/// A session either owns a child process or connects to an existing agent.
#[derive(Debug)]
pub enum Endpoint {
	Process(Start),
	Socket {
		path: PathBuf,
		hello: String,
		/// What a turn fails with when nothing listens at `path`.
		unavailable: Refusal,
	},
}

impl From<Start> for Endpoint {
	fn from(start: Start) -> Self {
		Self::Process(start)
	}
}

/// One harness's side of the adapter.
pub trait Plug {
	type Launch: Into<Endpoint>;
	/// How to start the harness for `open`, or why it cannot be.
	fn start(&mut self, open: &Open) -> Result<Self::Launch, Refusal>;
	/// One line the harness wrote.
	fn read(&mut self, line: &str) -> Out;
	/// A line the harness wrote too long to read, of which only its
	/// top-level scalar members are known. `None` when the plug cannot go on
	/// without the rest of the line.
	fn skipped(&mut self, skipped: &Skipped) -> Option<Out>;
	/// Give the harness the prompt `text`. It joins the work under way, or
	/// starts work when there is none.
	fn prompt(&mut self, token: u64, text: &str) -> Out;
	/// Stop the work under way. Each prompt the harness has not inserted
	/// either stays and starts the next work, or the harness refuses it as
	/// cancelled, and the plug reports whichever happened.
	fn cancel(&mut self) -> Out;
	/// Stop the work under way, and refuse as cancelled every prompt the
	/// harness has not inserted. A prompt the harness has not answered
	/// settles as it answers.
	fn close(&mut self) -> Out;
	/// Set the setting `config` to `value`, or say why it has no such
	/// setting or value.
	fn set(&mut self, token: u64, config: &str, value: &Value) -> Result<Out, Refusal>;
	/// The client's result for the request asked under `key`, or none when it
	/// gave an error.
	fn answer(&mut self, key: &str, result: Option<&Value>) -> Out;
	/// Why the harness exited with `code`, given the end of what it wrote to
	/// standard error.
	fn exited(&mut self, code: Option<i32>, stderr: &str) -> Refusal;
	/// Whether the plug hands the harness the MCP servers a session is
	/// given, so the agent offers stdio servers.
	fn relays_servers(&self) -> bool {
		false
	}
	/// Whether the plug reports the harness's state as `Event::State`, so the
	/// state the client reads is the harness's alone. Otherwise the agent
	/// reports work under way when a prompt is taken.
	fn reports_state(&self) -> bool {
		false
	}
}
