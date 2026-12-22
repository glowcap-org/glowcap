//! The external plug: an agent the bot does not start. A coding agent that
//! is already running attends the bot with `bot attend`, and each turn's
//! prompt goes to it there. It shows its work with `bot step` and
//! `bot thought`, and ends the turn with `bot answer`, or with `bot fail`
//! when it stops without an answer.
//!
//! The adapter connects to the attending agent over a Unix socket. The
//! session opens when the agent assigns it a key. The bot cannot confine
//! this agent or choose what it loads. Safe runs and scheduled check-ins
//! require controls the bot lacks here.
//!
//! The plug owns the turn. A prompt taken while the agent is idle starts
//! the next turn, and one taken while it works joins that turn. Each line
//! the plug shows the agent names its turn by an id, and a command that
//! names another turn is refused with no effect, so a late answer never
//! lands in the next turn. A step or a thought begins the turn it names.
//! A failure names no turn, because the agent that stops short may not
//! know one. It ends the open turn only if the agent began it, so an agent
//! that ends its own turn fails nothing it has yet to start on, unless the
//! failure says the agent stopped on an error, which may have struck as it
//! read the prompt. The plug answers each command with its [`Outcome`].

pub mod attend;
pub mod command;
mod wire;

use super::{
	Options,
	plug::{Endpoint, Event, Open, Out, Plug, Stop},
};
use crate::bot::harness::{
	Permission, Skipped,
	acp::rpc::{self, Refusal},
	lines::{self, str_at},
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use wire::{Command, NO_ID, Outcome, TOO_LONG, turn_of};
pub use wire::{MAX_TEXT_BYTES, Verb};

/// Why the plug cannot hold a safe run.
pub const UNCONFINED: &str =
	"the bot does not start an external agent, so it cannot keep it to a working directory. Use --permission full";
/// Why the plug opens no scheduled check-in.
pub const NO_CHECK_IN: &str =
	"An external agent runs no scheduled check-in, because the bot cannot open a fresh session with no tools in it";
/// Why an answer that names an earlier prompt of the turn is refused, and
/// the turn stays open: the agent has not read the follow-up it would close.
const JOINED: &str = "a follow-up joined this turn. Read it, then answer with its id";
/// Why a turn ended that its agent failed without a reason of its own.
const STOPPED_SHORT: &str = "the agent stopped before it answered";
/// Why a line that is no command is refused.
const NO_COMMAND: &str = "the bot takes a step, a thought, an answer, or a failure";
/// Why an answer with no text is refused, and the turn stays open.
const NO_ANSWER: &str = "an answer needs text. To end the turn and post nothing, answer with [[no reply]]";

/// The name `--harness` takes.
pub const NAME: &str = "external";
/// The socket an agent attends the bot at, in the directory that holds the
/// plug's sessions.
pub const SOCKET: &str = "agent.sock";

/// The open turn.
struct Turn {
	/// The prompt that started it.
	first: u64,
	/// Whether the agent has shown a step or a thought for it.
	begun: bool,
}

/// Whether an external agent can run with `permission`.
pub fn supports(permission: Permission) -> Result<(), &'static str> {
	match permission {
		Permission::Full => Ok(()),
		Permission::Safe => Err(UNCONFINED),
	}
}

pub struct External {
	options: Options,
	/// The session the client asked to continue, which names no state of
	/// the agent's: the agent keeps its own memory.
	resume: Option<String>,
	/// The session's instructions, shown with the first prompt.
	system: Option<String>,
	/// The session key, which starts the id of each of this run's turns.
	key: Option<String>,
	/// How many prompts the run has taken. The latest names the turn.
	prompts: u64,
	turn: Option<Turn>,
	/// How many steps and thoughts the plug has named.
	steps: u64,
}

impl External {
	pub fn new(options: Options) -> Self {
		Self {
			options,
			resume: None,
			system: None,
			key: None,
			prompts: 0,
			turn: None,
			steps: 0,
		}
	}

	/// The id of the latest prompt, which is the id of the open turn.
	fn id(&self) -> String {
		format!("{}.{}", self.key.as_deref().unwrap_or_default(), self.prompts)
	}

	/// Which prompt of the open turn `id` names, if it names one.
	fn named(&self, id: &str) -> Option<u64> {
		let (key, prompt) = turn_of(id)?;
		let first = self.turn.as_ref()?.first;
		(Some(key) == self.key.as_deref() && (first..=self.prompts).contains(&prompt)).then_some(prompt)
	}

	/// A line the attending agent reads.
	fn show(&self, kind: &str, mut shown: Value) -> String {
		shown["kind"] = json!(kind);
		shown["id"] = json!(self.id());
		let mut message = json!({});
		message["show"] = shown;
		lines::line(&message)
	}

	/// What the plug did with a command, for the process that sent it, and
	/// whether that ended the turn.
	fn result(request: &Value, outcome: &Outcome, ended: bool) -> String {
		let mut result = outcome.json();
		result["request"] = request.clone();
		if ended {
			result["ended"] = json!(true);
		}
		lines::line(&json!({"result": result}))
	}

	/// Which prompt of the open turn a command names, or the refusal of a
	/// command that names none.
	fn open(&self, command: &Command) -> Result<u64, Outcome> {
		let id = command.id.as_deref().ok_or_else(|| Outcome::Invalid(NO_ID.into()))?;
		self.named(id).ok_or(Outcome::Over)
	}

	/// Count a step or a thought, which begins the open turn.
	fn shown(&mut self) -> u64 {
		if let Some(turn) = &mut self.turn {
			turn.begun = true;
		}
		self.steps += 1;
		self.steps
	}

	/// What the agent sent: a step, a thought, or an answer for the open
	/// turn it names, or its failure of the open turn.
	fn command(&mut self, line: &Value) -> Out {
		let open = self.turn.is_some();
		let taken = Command::deserialize(line)
			.map_err(|_| Outcome::Invalid(NO_COMMAND.into()))
			.and_then(|command| self.taken(&command));
		let (events, outcome) = match taken {
			Ok(events) => (events, Outcome::Taken),
			Err(refused) => (Vec::new(), refused),
		};
		let ended = open && self.turn.is_none();
		Out {
			events,
			lines: vec![Self::result(&line["request"], &outcome, ended)],
		}
	}

	/// The events of a command the plug takes, or its refusal, which
	/// changed nothing.
	fn taken(&mut self, command: &Command) -> Result<Vec<Event>, Outcome> {
		let invalid = |why: &str| Outcome::Invalid(why.into());
		let Command { text, title, .. } = command;
		if text.len() + title.len() > MAX_TEXT_BYTES {
			return Err(invalid(TOO_LONG));
		}
		let wordless = text.trim().is_empty();
		Ok(match command.verb {
			Verb::Step => {
				self.open(command)?;
				if title.is_empty() {
					return Err(invalid("a step needs a title"));
				}
				let status = if command.failed { "failed" } else { "completed" };
				// A call first seen at its end begins and ends there.
				vec![Event::Update(json!({"sessionUpdate": "tool_call_update",
					"toolCallId": format!("s{}", self.shown()), "title": title, "status": status,
					"content": [{"type": "content", "content": {"type": "text", "text": text}}]}))]
			}
			Verb::Thought => {
				self.open(command)?;
				if wordless {
					return Err(invalid("a thought needs text"));
				}
				vec![Event::Update(json!({"sessionUpdate": "agent_thought_chunk",
					"messageId": format!("t{}", self.shown()), "content": {"type": "text", "text": text}}))]
			}
			Verb::Answer => {
				if self.open(command)? != self.prompts {
					return Err(invalid(JOINED));
				}
				if wordless {
					return Err(invalid(NO_ANSWER));
				}
				self.turn = None;
				vec![
					Event::Update(json!({"sessionUpdate": "agent_message_chunk",
						"messageId": format!("a{}", self.prompts), "content": {"type": "text", "text": text}})),
					Event::Idle(Stop::EndTurn),
				]
			}
			Verb::Fail => {
				if self.turn.take_if(|turn| turn.begun || command.unbegun).is_none() {
					return Err(Outcome::Over);
				}
				let why = if wordless { STOPPED_SHORT } else { text };
				vec![Event::Idle(Stop::Failed(Refusal::new(rpc::INTERNAL_ERROR, why)))]
			}
		})
	}

	/// End the open turn as cancelled, and tell the agent to stop.
	fn stop(&mut self) -> Out {
		if self.turn.take().is_none() {
			return Out::default();
		}
		Out {
			events: vec![Event::Idle(Stop::Cancelled)],
			lines: vec![self.show("stop", json!({}))],
		}
	}
}

impl Plug for External {
	type Launch = Endpoint;
	fn start(&mut self, open: &Open) -> Result<Endpoint, Refusal> {
		let invalid = |detail: &str| Refusal::new(rpc::INVALID_PARAMS, detail);
		supports(self.options.permission).map_err(invalid)?;
		if self.options.check_in {
			return Err(invalid(NO_CHECK_IN));
		}
		let sessions = self
			.options
			.sessions
			.as_ref()
			.ok_or_else(|| invalid("an external agent is found from --sessions"))?;
		let socket = socket(sessions).ok_or_else(|| invalid("--sessions names no directory beside its own"))?;
		self.resume.clone_from(&open.resume);
		self.system = open.system.as_ref().map(|system| system.text.clone());
		Ok(Endpoint::Socket {
			path: socket,
			hello: attend::hello(),
			unavailable: attend::NOBODY_ATTENDS,
		})
	}

	fn read(&mut self, line: &str) -> Out {
		let Ok(line) = serde_json::from_str::<Value>(line) else {
			return Out::default();
		};
		if self.key.is_none() {
			let Some(key) = str_at(&line, "/connected") else {
				return Out::default();
			};
			self.key = Some(key.to_owned());
			let session = self.resume.clone().unwrap_or_else(|| key.to_owned());
			return Out::events([Event::Opened {
				session,
				options: json!([]),
				commands: None,
			}]);
		}
		// Every other line is a command, and each one gets a result.
		self.command(&line)
	}

	/// [`attend`] reads no request longer than a full command encodes
	/// to, which is under the longest line the adapter reads, so the listener
	/// writes no line this long.
	fn skipped(&mut self, _: &Skipped) -> Option<Out> {
		None
	}

	fn prompt(&mut self, token: u64, text: &str) -> Out {
		let joins = self.turn.is_some();
		self.prompts += 1;
		self.turn.get_or_insert(Turn {
			first: self.prompts,
			begun: false,
		});
		let mut shown = json!({"text": text, "joins": joins});
		if let Some(system) = self.system.take() {
			shown["instructions"] = Value::String(system);
		}
		Out {
			events: vec![Event::Taken(token)],
			lines: vec![self.show("prompt", shown)],
		}
	}

	fn cancel(&mut self) -> Out {
		self.stop()
	}

	fn close(&mut self) -> Out {
		self.stop()
	}

	fn set(&mut self, _: u64, config: &str, _: &Value) -> Result<Out, Refusal> {
		let detail = format!("an external agent offers no setting {config}");
		Err(Refusal::new(rpc::INVALID_PARAMS, detail))
	}

	fn answer(&mut self, _: &str, _: Option<&Value>) -> Out {
		Out::default()
	}

	fn exited(&mut self, _: Option<i32>, _: &str) -> Refusal {
		Refusal::new(rpc::INTERNAL_ERROR, "the agent stopped attending this bot")
	}
}

/// The socket of the bot whose plug keeps a conversation's sessions in
/// `sessions`.
pub fn socket(sessions: &Path) -> Option<PathBuf> {
	Some(sessions.parent()?.join(SOCKET))
}

/// The socket of the bot whose directory is `root`, beside the plug's
/// sessions.
pub fn socket_of(root: &Path) -> PathBuf {
	crate::bot::store::harness_adapter(root, NAME).join(SOCKET)
}

#[cfg(test)]
mod tests;
