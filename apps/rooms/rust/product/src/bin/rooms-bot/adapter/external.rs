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
//! A command that names the open turn begins it. A failure can target the
//! exact latest prompt. Without an id it ends a turn the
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
use crate::bot::act::TURN_ENVIRONMENT;
use crate::bot::harness::{
	Extensions, FailureKind, Permission, Requested, Skipped,
	acp::rpc::{self, Refusal},
	lines,
};
use serde::de::IgnoredAny;
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
pub use wire::Verb;
use wire::{Command, Connected, Environment, Line, NO_COMMAND, Numbered, Outcome, Reply, Shown, TOO_LONG, turn_of};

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
	"the bot does not start an external agent, so it cannot choose its model. Leave out --model and --effort";
/// Why the plug opens no scheduled check-in.
pub const NO_CHECK_IN: &str =
	"An external agent runs no scheduled check-in, because the bot cannot open a fresh session with no tools in it";
/// Why an answer that names an earlier prompt of the turn is refused, and
/// the turn stays open: the agent has not read the follow-up it would close.
const JOINED: &str = "a follow-up joined this turn. Read it, then answer with its id";
/// What a turn fails with when nothing listens at the socket.
const NOBODY_ATTENDS: &str = "no agent attends this bot. Run glowcap apps rooms bot attend --dir <bot directory> in the agent that answers for it, then send the message again";
/// Why a turn ended that its agent failed without a reason of its own.
const STOPPED_SHORT: &str = "the agent stopped before it answered";
/// Why an answer with no text is refused, and the turn stays open.
const NO_ANSWER: &str = "an answer needs --text. To end the turn and post nothing, answer with [[no reply]]";

/// The opening failure when the listener's first line is not its greeting,
/// which is a listener from another version.
const NO_GREETING: &str = "the agent's bot attend did not greet this bot in a form it reads. Restart bot attend with the \
	same glowcap as the bot";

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

/// Whether an external agent can run with `permission` and `extensions`.
fn supports(permission: Permission, extensions: Extensions) -> Result<(), &'static str> {
	match (permission, extensions) {
		(Permission::Safe, _) => Err(UNCONFINED),
		(Permission::Full, Extensions::None) => Err(LOADS_ITS_OWN),
		(Permission::Full, Extensions::Installed) => Ok(()),
	}
}

/// Whether an external agent can hold what `serve` was asked for. The bot
/// starts nothing here, so a permission, extensions, session scope, or
/// model it cannot give the agent is refused instead of stored and ignored.
pub fn holds(asked: Requested<'_>) -> Result<(), &'static str> {
	supports(asked.permission, asked.extensions)?;
	if !asked.shared_session {
		return Err(ONE_MEMORY);
	}
	if asked.model.is_some() || asked.effort.is_some() {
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
	let mut names: Vec<&str> = REPORTABLE.iter().map(|(kind, ..)| kind.as_str()).collect();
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
	fn command(&mut self, Numbered { request, command }: Numbered<Command>) -> Out {
		let open = self.turn.is_some();
		let (events, outcome) = match self.taken(command) {
			Ok(events) => (events, Outcome::Taken),
			Err(refused) => (Vec::new(), refused),
		};
		let ended = open && self.turn.is_none();
		Out {
			events,
			lines: vec![line(Line::Reply(Reply {
				request,
				outcome,
				ended,
			}))],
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
					return Err(invalid("a step needs --title"));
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
					return Err(invalid("a thought needs --text"));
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
			Command::FailPrompt { id, text, kind } => {
				if id != self.id() {
					return Err(Outcome::Over);
				}
				self.failed(&text, true, kind)?
			}
			Command::Fail { text, unbegun, kind } => self.failed(&text, unbegun, kind)?,
		})
	}

	fn failed(&mut self, text: &str, unbegun: bool, kind: Option<FailureKind>) -> Result<Vec<Event>, Outcome> {
		let why = if text.trim().is_empty() { STOPPED_SHORT } else { text };
		let refusal = reported(kind, why).ok_or_else(|| Outcome::Invalid(no_kind()))?;
		if self.turn.take_if(|turn| turn.begun || unbegun).is_none() {
			return Err(Outcome::Over);
		}
		Ok(vec![Event::Idle(Stop::Failed(refusal))])
	}

	/// End the open turn as cancelled, and tell the agent to stop.
	fn stop(&mut self) -> Out {
		if self.turn.take().is_none() {
			return Out::default();
		}
		Out {
			events: vec![Event::Idle(Stop::Cancelled)],
			lines: vec![line(Line::Show(Shown::Stop { id: self.id() }))],
		}
	}
}

impl Plug for External {
	type Launch = Endpoint;
	fn start(&mut self, open: &Open) -> Result<Endpoint, Refusal> {
		let invalid = |detail: &str| Refusal::new(rpc::INVALID_PARAMS, detail);
		supports(self.options.permission, self.options.extensions).map_err(invalid)?;
		let sessions = self
			.options
			.sessions
			.as_ref()
			.ok_or_else(|| invalid("an external agent is found from --sessions"))?;
		let directory = sessions
			.parent()
			.ok_or_else(|| invalid("--sessions names no directory beside its own"))?;
		self.resume.clone_from(&open.resume);
		self.system = open.system.as_ref().map(|system| system.text.clone());
		Ok(Endpoint::Socket {
			path: directory.join(SOCKET),
			hello: hello(),
			unavailable: Refusal::new(rpc::INTERNAL_ERROR, NOBODY_ATTENDS).of_kind(rpc::UNATTENDED),
		})
	}

	fn read(&mut self, line: &str) -> Out {
		if self.key.is_none() {
			let Ok(Connected { key }) = serde_json::from_str(line) else {
				return Out::events([Event::NotOpened(Refusal::new(rpc::INTERNAL_ERROR, NO_GREETING))]);
			};
			let session = self.resume.clone().unwrap_or_else(|| key.clone());
			self.key = Some(key);
			return Out::events([Event::Opened {
				session,
				options: json!([]),
				commands: None,
			}]);
		}
		// Every other line is a command. One the plug cannot read is refused
		// by its number, and a line with no number has nobody to answer.
		if let Ok(command) = serde_json::from_str(line) {
			return self.command(command);
		}
		let Ok(Numbered { request, .. }) = serde_json::from_str::<Numbered<IgnoredAny>>(line) else {
			return Out::default();
		};
		Out {
			events: Vec::new(),
			lines: vec![self::line(Line::Reply(Reply {
				request,
				outcome: Outcome::Invalid(NO_COMMAND.into()),
				ended: false,
			}))],
		}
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
		let shown = Shown::Prompt {
			id: self.id(),
			text: text.to_owned(),
			joins,
			instructions: self.system.take(),
			env: Environment::new(),
		};
		Out {
			events: vec![Event::Taken(token)],
			lines: vec![line(Line::Show(shown))],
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

/// The directory that holds the agent socket of the bot whose directory is
/// `root`, and each conversation's sessions beside it.
fn directory_of(root: &Path) -> PathBuf {
	crate::bot::store::harness_adapter(root, NAME)
}

/// One line the adapter writes to the socket.
fn line(line: Line) -> String {
	lines::line(&json!(line))
}

/// The greeting that opens a session, which carries the bot's turn
/// variables and no other.
fn hello() -> String {
	let environment = TURN_ENVIRONMENT
		.iter()
		.filter_map(|name| Some(((*name).to_owned(), std::env::var(name).ok()?)));
	line(Line::Hello(environment.collect()))
}

#[cfg(test)]
mod tests;
