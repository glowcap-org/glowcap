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
//! lands in the next turn.
//!
//! A command that names the open turn begins it. A failure names no turn,
//! because the agent that stops short may not know one. It ends a turn the
//! agent has begun. With `unbegun` it also ends one the agent has not,
//! because an error can strike as the agent reads the prompt. The plug
//! answers each command with its [`Outcome`].

pub mod attend;
pub mod command;
mod wire;

use super::{
	Options,
	plug::{Endpoint, Event, Open, Out, Plug, Stop},
};
use crate::bot::harness::{
	Extensions, FailureKind, Permission, Requested, Skipped,
	acp::rpc::{self, Refusal},
	lines,
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
pub use wire::Verb;
use wire::{Command, NO_COMMAND, Outcome, PROMPT, Reply, STOP, TOO_LONG, turn_of};

/// Why the plug cannot hold a safe run.
pub const UNCONFINED: &str =
	"the bot does not start an external agent, so it cannot keep it to a working directory. Use --permission full";
/// Why the plug cannot leave out what its agent's operator installed.
pub const LOADS_ITS_OWN: &str =
	"the bot does not start an external agent, so it cannot choose what the agent loads. Use --extensions installed";
/// Why the plug cannot keep a session for each conversation.
pub const ONE_MEMORY: &str = "an external agent answers every conversation from one memory, and only --session-scope bot \
	 tells it to keep them apart. Use --session-scope bot";
/// Why the plug takes no model.
pub const OWN_MODEL: &str =
	"the bot does not start an external agent, so it cannot choose its model. Leave out --model";
/// Why the plug opens no scheduled check-in.
pub const NO_CHECK_IN: &str =
	"An external agent runs no scheduled check-in, because the bot cannot open a fresh session with no tools in it";
/// Why an answer that names an earlier prompt of the turn is refused, and
/// the turn stays open: the agent has not read the follow-up it would close.
const JOINED: &str = "a follow-up joined this turn. Read it, then answer with its id";
/// Why a turn ended that its agent failed without a reason of its own.
const STOPPED_SHORT: &str = "the agent stopped before it answered";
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
	/// Whether the agent has sent a command that names it.
	begun: bool,
}

/// Whether an external agent can run with `permission`.
pub fn supports(permission: Permission) -> Result<(), &'static str> {
	match permission {
		Permission::Full => Ok(()),
		Permission::Safe => Err(UNCONFINED),
	}
}

/// Whether an external agent can hold what `serve` was asked for. The bot
/// starts nothing here, so a permission, extensions, session scope, or
/// model it cannot give the agent is refused instead of stored and ignored.
pub fn holds(asked: Requested<'_>) -> Result<(), &'static str> {
	supports(asked.permission)?;
	if asked.extensions != Extensions::Installed {
		return Err(LOADS_ITS_OWN);
	}
	if !asked.shared_session {
		return Err(ONE_MEMORY);
	}
	if asked.model.is_some() {
		return Err(OWN_MODEL);
	}
	Ok(())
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
	updates: u64,
}

/// The kinds of failure an agent can report, each with the code and class
/// of the refusal that fails its turn that way, which
/// [`refusal_kind`](crate::bot::harness::acp::refusal_kind) reads back as
/// the kind. Every other kind is the bot's own to find.
const REPORTABLE: [(FailureKind, i64, Option<&str>); 5] = [
	(FailureKind::SignIn, rpc::AUTH_REQUIRED, None),
	(FailureKind::UsageLimit, rpc::INTERNAL_ERROR, Some("usage_limit")),
	(FailureKind::Declined, rpc::INTERNAL_ERROR, Some("policy")),
	(FailureKind::Outage, rpc::INTERNAL_ERROR, Some("provider_error")),
	(FailureKind::Crash, rpc::INTERNAL_ERROR, None),
];

/// The refusal that fails a turn as `kind` with the agent's own `why`, or
/// none for a kind an agent cannot report. An agent that names no kind
/// crashed.
fn reported(kind: Option<FailureKind>, why: &str) -> Option<Refusal> {
	let kind = kind.unwrap_or(FailureKind::Crash);
	let (_, code, class) = REPORTABLE.iter().find(|(reportable, ..)| *reportable == kind)?;
	let refusal = Refusal::new(*code, why);
	Some(match class {
		Some(class) => refusal.of_kind(class),
		None => refusal,
	})
}

/// Whether an agent can report `kind`.
fn reportable(kind: FailureKind) -> bool {
	REPORTABLE.iter().any(|(reportable, ..)| *reportable == kind)
}

/// Why a kind an agent cannot report is refused, which names each one it
/// can by the name `--kind` takes.
fn no_kind() -> String {
	let mut names: Vec<String> = REPORTABLE
		.iter()
		.filter_map(|(kind, ..)| Some(serde_json::to_value(kind).ok()?.as_str()?.to_owned()))
		.collect();
	let last = names.pop().unwrap_or_default();
	format!("--kind takes {}, or {last}", names.join(", "))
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
			updates: 0,
		}
	}

	/// The id of the latest prompt, which is the id of the open turn.
	fn id(&self) -> String {
		format!("{}.{}", self.key.as_deref().unwrap_or_default(), self.prompts)
	}

	/// A line the attending agent reads about the open turn.
	fn show(&self, kind: &str, body: Value) -> String {
		lines::line(&wire::show(wire::shown(kind, &self.id(), body)))
	}

	/// Which prompt of the open turn `id` names, which begins that turn,
	/// or the refusal of an id that names another.
	fn open(&mut self, id: &str) -> Result<u64, Outcome> {
		let named = turn_of(id).zip(self.turn.as_mut()).and_then(|((key, prompt), turn)| {
			let named = Some(key) == self.key.as_deref() && (turn.first..=self.prompts).contains(&prompt);
			named.then(|| {
				turn.begun = true;
				prompt
			})
		});
		named.ok_or(Outcome::Over)
	}

	/// The number of the next step or thought.
	fn update(&mut self) -> u64 {
		self.updates += 1;
		self.updates
	}

	/// What the agent sent: a step, a thought, or an answer for the open
	/// turn it names, or its failure of the open turn.
	fn command(&mut self, line: &Value) -> Out {
		let open = self.turn.is_some();
		let taken = Command::deserialize(line)
			.map_err(|_| Outcome::Invalid(NO_COMMAND.into()))
			.and_then(|command| self.taken(command));
		let (events, outcome) = match taken {
			Ok(events) => (events, Outcome::Taken),
			Err(refused) => (Vec::new(), refused),
		};
		let ended = open && self.turn.is_none();
		Out {
			events,
			lines: vec![lines::line(&Reply::to(line, &outcome, ended))],
		}
	}

	/// The events of a command the plug takes, or its refusal, which ended
	/// nothing.
	fn taken(&mut self, command: Command) -> Result<Vec<Event>, Outcome> {
		let invalid = |why: &str| Outcome::Invalid(why.into());
		if command.too_long() {
			return Err(invalid(TOO_LONG));
		}
		Ok(match command {
			Command::Step {
				id,
				title,
				text,
				failed,
			} => {
				self.open(&id)?;
				if title.is_empty() {
					return Err(invalid("a step needs a title"));
				}
				let status = if failed { "failed" } else { "completed" };
				// A call first seen at its end begins and ends there.
				vec![Event::Update(json!({"sessionUpdate": "tool_call_update",
					"toolCallId": format!("s{}", self.update()), "title": title, "status": status,
					"content": [{"type": "content", "content": {"type": "text", "text": text}}]}))]
			}
			Command::Thought { id, text } => {
				self.open(&id)?;
				if text.trim().is_empty() {
					return Err(invalid("a thought needs text"));
				}
				vec![Event::Update(json!({"sessionUpdate": "agent_thought_chunk",
					"messageId": format!("t{}", self.update()), "content": {"type": "text", "text": text}}))]
			}
			Command::Answer { id, text } => {
				if self.open(&id)? != self.prompts {
					return Err(invalid(JOINED));
				}
				if text.trim().is_empty() {
					return Err(invalid(NO_ANSWER));
				}
				self.turn = None;
				vec![
					Event::Update(json!({"sessionUpdate": "agent_message_chunk",
						"messageId": format!("a{}", self.prompts), "content": {"type": "text", "text": text}})),
					Event::Idle(Stop::EndTurn),
				]
			}
			Command::Fail { text, unbegun, kind } => {
				let why = if text.trim().is_empty() { STOPPED_SHORT } else { &text };
				let refusal = reported(kind, why).ok_or_else(|| invalid(&no_kind()))?;
				if self.turn.take_if(|turn| turn.begun || unbegun).is_none() {
					return Err(Outcome::Over);
				}
				vec![Event::Idle(Stop::Failed(refusal))]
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
			lines: vec![self.show(STOP, json!({}))],
		}
	}
}

impl Plug for External {
	type Launch = Endpoint;
	fn start(&mut self, open: &Open) -> Result<Endpoint, Refusal> {
		let invalid = |detail: &str| Refusal::new(rpc::INVALID_PARAMS, detail);
		supports(self.options.permission).map_err(invalid)?;
		if self.options.extensions != Extensions::Installed {
			return Err(invalid(LOADS_ITS_OWN));
		}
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
			unavailable: Refusal::new(rpc::INTERNAL_ERROR, attend::NOBODY_ATTENDS).of_kind(rpc::UNATTENDED),
		})
	}

	fn read(&mut self, line: &str) -> Out {
		let Ok(line) = serde_json::from_str::<Value>(line) else {
			return Out::default();
		};
		if self.key.is_none() {
			let Some(key) = wire::connected_of(&line) else {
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
			lines: vec![self.show(PROMPT, shown)],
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
		Refusal::new(rpc::INTERNAL_ERROR, "the agent stopped attending this bot").of_kind(rpc::UNATTENDED)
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
