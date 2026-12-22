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
//! the plug shows the agent names its turn by an id, and a step or an
//! answer that names another turn is refused with no effect, so a late
//! answer never lands in the next turn. A failure names no turn, because
//! the agent that stops short may not know one, and ends the turn under
//! way. The plug answers each one with what it did, under one of the
//! outcome names below.

pub mod attend;

use super::{
	Options,
	plug::{Endpoint, Event, Open, Out, Plug, Stop},
};
use crate::bot::harness::{
	Permission, Skipped,
	acp::rpc::{self, Refusal},
	lines::{self, str_at},
};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};

/// Why the plug cannot hold a safe run.
pub const UNCONFINED: &str =
	"the bot does not start an external agent, so it cannot keep it to a working directory. Use --permission full";
/// Why the plug opens no scheduled check-in.
pub const NO_CHECK_IN: &str =
	"An external agent runs no scheduled check-in, because the bot cannot open a fresh session with no tools in it";
/// The outcome of a step or an answer the plug took.
pub const TAKEN: &str = "taken";
/// The outcome of one that names a turn no longer under way, which had no
/// effect.
pub const OVER: &str = "over";
/// The outcome of one the plug cannot act on, with the reason, which had no
/// effect.
pub const INVALID: &str = "invalid";
/// The most bytes of title and text one step or answer carries.
pub const MAX_TEXT_BYTES: usize = 256 * 1024;
/// Why a step or an answer with more text is refused.
const TOO_LONG: &str = "the text is longer than a step or an answer carries. Send less, or send a file with bot send";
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

/// The session key and the prompt number a turn id names. The listener
/// routes by the key, and the plug finds the turn by the number.
fn turn_of(id: &str) -> Option<(&str, u64)> {
	let (key, prompt) = id.split_once('.')?;
	Some((key, prompt.parse().ok()?))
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
	/// The prompt that started the turn under way.
	turn: Option<u64>,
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

	/// The id of the latest prompt, which is the id of the turn under way.
	fn id(&self) -> String {
		format!("{}.{}", self.key.as_deref().unwrap_or_default(), self.prompts)
	}

	/// Which prompt of the turn under way `id` names, if it names one.
	fn named(&self, id: &str) -> Option<u64> {
		let (key, prompt) = turn_of(id)?;
		(Some(key) == self.key.as_deref() && (self.turn?..=self.prompts).contains(&prompt)).then_some(prompt)
	}

	/// A line the attending agent reads.
	fn show(&self, kind: &str, mut shown: Value) -> String {
		shown["kind"] = json!(kind);
		shown["id"] = json!(self.id());
		let mut message = json!({});
		message["show"] = shown;
		lines::line(&message)
	}

	/// What the plug did with a step or an answer, for the command that
	/// sent it.
	fn result(request: &Value, outcome: &str, why: Value) -> String {
		lines::line(&json!({"result": {"request": request["request"], outcome: why}}))
	}

	fn invalid(request: &Value, why: &str) -> Out {
		Out::lines([Self::result(request, INVALID, json!(why))])
	}

	/// End the turn under way as failed, for an agent that stopped short
	/// of an answer.
	fn fail(&mut self, request: &Value) -> Out {
		let why = str_at(request, "/text").filter(|why| !why.trim().is_empty());
		let why = why.unwrap_or(STOPPED_SHORT);
		if why.len() > MAX_TEXT_BYTES {
			return Self::invalid(request, TOO_LONG);
		}
		if self.turn.take().is_none() {
			return Out::lines([Self::result(request, OVER, json!(true))]);
		}
		Out {
			events: vec![Event::Idle(Stop::Failed(Refusal::new(rpc::INTERNAL_ERROR, why)))],
			lines: vec![Self::result(request, TAKEN, json!(true))],
		}
	}

	/// The agent's step, thought, or answer, when it names the turn under
	/// way, or its failure of that turn.
	fn verb(&mut self, request: &Value) -> Out {
		if str_at(request, "/verb") == Some("fail") {
			return self.fail(request);
		}
		let Some(prompt) = str_at(request, "/id").and_then(|id| self.named(id)) else {
			return Out::lines([Self::result(request, OVER, json!(true))]);
		};
		let text = str_at(request, "/text").unwrap_or_default();
		let title = str_at(request, "/title").unwrap_or_default();
		if text.len() + title.len() > MAX_TEXT_BYTES {
			return Self::invalid(request, TOO_LONG);
		}
		let events = match str_at(request, "/verb") {
			Some("step") => {
				if title.is_empty() {
					return Self::invalid(request, "a step needs a title");
				}
				self.steps += 1;
				let status = if request["failed"] == json!(true) {
					"failed"
				} else {
					"completed"
				};
				// A call first seen at its end begins and ends there.
				vec![Event::Update(json!({"sessionUpdate": "tool_call_update",
					"toolCallId": format!("s{}", self.steps), "title": title, "status": status,
					"content": [{"type": "content", "content": {"type": "text", "text": text}}]}))]
			}
			Some("thought") => {
				if text.trim().is_empty() {
					return Self::invalid(request, "a thought needs text");
				}
				self.steps += 1;
				vec![Event::Update(json!({"sessionUpdate": "agent_thought_chunk",
					"messageId": format!("t{}", self.steps), "content": {"type": "text", "text": text}}))]
			}
			Some("answer") => {
				if prompt != self.prompts {
					return Self::invalid(request, JOINED);
				}
				if text.trim().is_empty() {
					return Self::invalid(request, NO_ANSWER);
				}
				self.turn = None;
				vec![
					Event::Update(json!({"sessionUpdate": "agent_message_chunk",
						"messageId": format!("a{}", self.prompts), "content": {"type": "text", "text": text}})),
					Event::Idle(Stop::EndTurn),
				]
			}
			_ => return Self::invalid(request, "the bot takes a step, a thought, an answer, or a failure"),
		};
		Out {
			events,
			lines: vec![Self::result(request, TAKEN, json!(true))],
		}
	}

	/// End the turn under way as cancelled, and tell the agent to stop.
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
		// Every other line is a request, and each one gets a result.
		self.verb(&line)
	}

	/// [`attend`] reads no request longer than a full step or answer encodes
	/// to, which is under the longest line the adapter reads, so the listener
	/// writes no line this long.
	fn skipped(&mut self, _: &Skipped) -> Option<Out> {
		None
	}

	fn prompt(&mut self, token: u64, text: &str) -> Out {
		let joins = self.turn.is_some();
		self.prompts += 1;
		self.turn.get_or_insert(self.prompts);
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
