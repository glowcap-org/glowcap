//! The Pi plug: Pi run as `pi --mode rpc`, one process per session. Every
//! run keeps the sign-in and reads the context files of its working
//! directory, as Pi does when its operator starts it there. When the operator
//! chose what they installed, Pi loads all of it and its own settings decide
//! which working directory it trusts. Otherwise the run loads none of it. Pi
//! has no sandbox, so a safe run is refused.
//!
//! Pi names its session and settings in answers to the commands the plug
//! writes first, and the session opens once they arrive. A prompt steers
//! the work under way, or starts work when there is none, as [`steers`]
//! says. Pi's text and reasoning arrive as deltas of messages the plug
//! names, and its tools, failures, and extension dialogs read as
//! [`records`] says.
mod paths;
mod records;
mod steers;

pub use records::{ended, exited as exit_refusal, failure};

use super::plug::{Event, Open, Out, Plug, Start, Stop};
use crate::bot::harness::{
	Extensions, Permission, Skipped,
	acp::rpc::{self, Refusal},
	lines::{self, resumable, str_at},
};
use paths::Dirs;
use records::{Dialog, Record, UnderWay};
use serde_json::{Value, json};
use std::{
	collections::{BTreeMap, VecDeque},
	ffi::OsString,
	path::PathBuf,
};
use steers::Steers;

/// Only the Rooms harness prepares this extension in its private state.
pub const ROOMS_EXTENSION: &str = "rooms-mcp.js";

/// What a run turns off when it loads nothing its operator installed.
pub const NOTHING_INSTALLED: [&str; 5] = [
	"--no-extensions",
	"--no-skills",
	"--no-mcp",
	"--no-prompt-templates",
	"--no-approve",
];

/// The commands that answer what the session is, by the id each is sent
/// with, which also names its answer.
const OPENING: [(&str, &str); 4] = [
	("state", "get_state"),
	("models", "get_available_models"),
	("levels", "get_available_thinking_levels"),
	("commands", "get_commands"),
];

/// Why a session given MCP servers is refused. The Rooms tools reach Pi
/// through its extension instead.
pub const NO_SERVERS: &str = "the Pi plug starts no MCP servers";

/// Why a safe run is refused.
pub const UNCONFINED: &str = "Pi has no sandbox or approval mode, so it cannot be held to its working directory. \
	Use --permission full, in a container or as a separate user if the machine matters";

pub struct Pi {
	pub(super) rooms_mcp: bool,
	/// Where Pi keeps the conversation's sessions.
	sessions: PathBuf,
	extensions: Extensions,
	permission: Permission,
	/// Whether the session opened.
	open: bool,
	settings: Settings,
	steers: Steers,
	/// The setting changes Pi has not answered, by the id each was sent
	/// with.
	sets: BTreeMap<String, (u64, Change)>,
	/// The model changes Pi took whose new thinking levels it has not
	/// listed, by token, oldest first. Each settles with those levels.
	awaiting_levels: VecDeque<u64>,
	/// The dialogs the client has not answered, by Pi's id.
	dialogs: BTreeMap<String, Dialog>,
	/// The message and the thought being written, by the id the plug gave.
	message: Option<String>,
	thought: Option<String>,
	/// How many messages and thoughts the plug has named.
	named: u64,
	/// Why the last run failed, which its settling reports.
	failed: Option<Refusal>,
	/// What each tool call under way holds until it ends, by the call's id.
	under_way: BTreeMap<String, UnderWay>,
	/// The directories Pi resolves a path from.
	dirs: Dirs,
}

/// A setting change Pi has not answered.
enum Change {
	Model,
	Thinking(String),
}

/// What Pi says the session is.
#[derive(Default)]
struct Settings {
	session: Option<String>,
	/// The model, as `provider/id`.
	model: Option<String>,
	/// The models Pi has a credential for: `provider/id` and a name.
	models: Option<Vec<(String, String)>>,
	thinking: Option<String>,
	levels: Option<Vec<String>>,
}

impl Pi {
	/// A plug for Pi with its home at `home`, which `~` names in a path.
	pub fn new(sessions: PathBuf, home: Option<PathBuf>, extensions: Extensions, permission: Permission) -> Self {
		Self {
			rooms_mcp: false,
			sessions,
			extensions,
			permission,
			open: false,
			settings: Settings::default(),
			steers: Steers::default(),
			sets: BTreeMap::new(),
			awaiting_levels: VecDeque::new(),
			dialogs: BTreeMap::new(),
			message: None,
			thought: None,
			named: 0,
			failed: None,
			under_way: BTreeMap::new(),
			dirs: Dirs {
				cwd: PathBuf::new(),
				home,
			},
		}
	}

	/// Whether Pi can run with `permission`. It cannot be held to its working
	/// directory.
	pub fn supports(permission: Permission) -> Result<(), &'static str> {
		match permission {
			Permission::Full => Ok(()),
			Permission::Safe => Err(UNCONFINED),
		}
	}

	fn response(&mut self, line: &Value) -> Out {
		let id = str_at(line, "/id").unwrap_or_default().to_owned();
		let data = line.get("data").cloned().unwrap_or(Value::Null);
		let refusal = (line.get("success").and_then(Value::as_bool) != Some(true)).then(|| {
			let error = str_at(line, "/error").and_then(|error| error.lines().next());
			records::failure(error.unwrap_or("Pi refused the command"))
		});
		match (str_at(line, "/command").unwrap_or_default(), refusal) {
			("prompt", refusal) => self.steers.answered(&id, &data, refusal).unwrap_or_default(),
			// Pi takes back its queue whatever else is wrong.
			("clear_queue", _) => self.steers.cleared(&data),
			("set_model" | "set_thinking_level", refusal) => {
				let Some((token, change)) = self.sets.remove(&id) else {
					return Out::default();
				};
				if let Some(refusal) = refusal {
					let refusal = Refusal::new(rpc::INVALID_PARAMS, refusal.message);
					return Out::events([Event::Settled(token, Err(refusal))]);
				}
				let mut out = Out::default();
				match change {
					Change::Model => {
						self.settings.model = model(Some(&data));
						// The thinking levels a model offers are its own, so the
						// change settles once Pi lists the new model's.
						self.settings.levels = None;
						out.lines.push(command("levels", "get_available_thinking_levels"));
						self.awaiting_levels.push_back(token);
					}
					Change::Thinking(level) => {
						self.settings.thinking = Some(level);
						out.events.push(Event::Settled(token, Ok(self.options())));
					}
				}
				out
			}
			(_, Some(refusal)) if !self.open && ["state", "models", "levels"].contains(&id.as_str()) => {
				let detail = format!("Pi did not say what the session is: {}", refusal.message);
				self.open = true;
				Out::events([Event::NotOpened(Refusal {
					message: detail,
					..refusal
				})])
			}
			("get_state", None) => {
				self.settings.session = str_at(&data, "/sessionId").map(str::to_owned);
				self.settings.model = model(data.get("model"));
				self.settings.thinking = str_at(&data, "/thinkingLevel").map(str::to_owned);
				self.opened()
			}
			("get_available_models", None) => {
				let listed = data.get("models").and_then(Value::as_array).into_iter().flatten();
				let models = listed.filter_map(|listed| {
					let name = str_at(listed, "/name").or_else(|| str_at(listed, "/id"))?;
					Some((model(Some(listed))?, name.to_owned()))
				});
				self.settings.models = Some(models.collect());
				self.opened()
			}
			// A model whose levels Pi will not list offers none.
			("get_available_thinking_levels", Some(_)) if self.open => {
				self.settings.levels = Some(Vec::new());
				self.levels_listed()
			}
			("get_available_thinking_levels", None) => {
				let levels = data.get("levels").and_then(Value::as_array).into_iter().flatten();
				let levels = levels.filter_map(|level| level.as_str().map(str::to_owned));
				self.settings.levels = Some(levels.collect());
				if self.open {
					return self.levels_listed();
				}
				self.opened()
			}
			("get_commands", None) => Out::events([Event::Update(records::commands(&data))]),
			("get_session_stats", None) => Out::events(records::usage(&data).map(Event::Update)),
			_ => Out::default(),
		}
	}

	/// The session's levels changed: the model change that waits for them
	/// settles with them, and otherwise the options are reported.
	fn levels_listed(&mut self) -> Out {
		let options = self.options();
		Out::events([match self.awaiting_levels.pop_front() {
			Some(token) => Event::Settled(token, Ok(options)),
			None => Event::Options(options),
		}])
	}

	/// The session opens once Pi has said what it is.
	fn opened(&mut self) -> Out {
		let Settings {
			session: Some(session),
			models: Some(_),
			levels: Some(_),
			..
		} = &self.settings
		else {
			return Out::default();
		};
		if self.open {
			return Out::default();
		}
		self.open = true;
		Out::events([Event::Opened {
			session: session.clone(),
			options: self.options(),
		}])
	}

	/// The session's settings as ACP's `configOptions`: the model, with the
	/// models grouped by provider, and the thinking level when the model
	/// offers more than one. Pi lists the models it holds a credential for,
	/// and its current model stands among them even when it holds none, so a
	/// turn on that model reaches Pi and fails for the credential it lacks.
	fn options(&self) -> Value {
		let mut options = Vec::new();
		if let Some(current) = &self.settings.model {
			let listed = self.settings.models.as_deref().unwrap_or_default();
			let unlisted = (!listed.iter().any(|(model, _)| model == current)).then(|| {
				let id = current.split_once('/').map_or(current.as_str(), |(_, id)| id);
				(current.clone(), id.to_owned())
			});
			let mut groups: Vec<(&str, Vec<Value>)> = Vec::new();
			for (model, name) in listed.iter().chain(&unlisted) {
				let provider = model.split_once('/').map_or("", |(provider, _)| provider);
				let value = json!({"value": model, "name": name});
				match groups.iter_mut().find(|(named, _)| *named == provider) {
					Some((_, values)) => values.push(value),
					None => groups.push((provider, vec![value])),
				}
			}
			let groups: Vec<Value> = groups
				.into_iter()
				.map(|(provider, values)| json!({"groupId": provider, "name": provider, "options": values}))
				.collect();
			options.push(
				json!({"configId": "model", "name": "Model", "category": "model", "type": "select",
				"currentValue": current, "options": groups}),
			);
		}
		let levels = self.settings.levels.as_deref().unwrap_or_default();
		if let Some(current) = &self.settings.thinking
			&& levels.len() > 1
		{
			let values: Vec<Value> = levels
				.iter()
				.map(|level| json!({"value": level, "name": level}))
				.collect();
			options.push(
				json!({"configId": "thought_level", "name": "Thinking", "category": "thought_level",
				"type": "select", "currentValue": current, "options": values}),
			);
		}
		Value::Array(options)
	}

	/// A message began or ended, so the next delta names a new one.
	fn ended_message(&mut self) {
		self.message = None;
		self.thought = None;
	}

	/// A delta of the message or the thought being written, which the plug
	/// names when it begins.
	fn chunk(&mut self, kind: &str, delta: &str) -> Out {
		let next = self.named + 1;
		let (slot, prefix) = match kind {
			"agent_thought_chunk" => (&mut self.thought, 't'),
			_ => (&mut self.message, 'm'),
		};
		let id = match slot {
			Some(id) => id.clone(),
			None => {
				let id = format!("{prefix}{next}");
				*slot = Some(id.clone());
				self.named = next;
				id
			}
		};
		Out::events([Event::Update(json!({"sessionUpdate": kind, "messageId": id,
			"content": {"type": "text", "text": delta}}))])
	}

	/// Pi settled: its work ended, cancelled, failed, or finished, and the
	/// plug asks how much of the context the session now uses.
	fn settled(&mut self, line: &Value) -> Out {
		let stop = if line.get("aborted").and_then(Value::as_bool) == Some(true) {
			Stop::Cancelled
		} else {
			self.failed.take().map_or(Stop::EndTurn, Stop::Failed)
		};
		let mut out = Out {
			events: vec![Event::Idle(stop)],
			lines: vec![command("stats", "get_session_stats")],
		};
		out.extend(self.steers.settled());
		out
	}
}

impl Plug for Pi {
	/// Pi starts in the session's directory with the session's instructions
	/// appended to its own, and continues the session the client named. Pi
	/// names its sessions by UUID, so another name is refused before it
	/// reaches a command line.
	fn start(&mut self, open: &Open) -> Result<Start, Refusal> {
		Self::supports(self.permission).map_err(|detail| Refusal::new(rpc::INVALID_PARAMS, detail))?;
		if open.servers.as_array().is_none_or(|servers| !servers.is_empty()) {
			return Err(Refusal::new(rpc::INVALID_PARAMS, NO_SERVERS));
		}
		self.dirs.cwd = open.cwd.clone();
		let mut args: Vec<OsString> = ["--mode", "rpc", "--session-dir"].map(OsString::from).into();
		args.push(self.sessions.clone().into());
		if let Some(asked) = &open.resume {
			let session = resumable(Some(asked)).ok_or_else(|| {
				let detail = format!("Pi names its sessions by UUID, and {asked} is not one");
				Refusal::new(rpc::RESOURCE_NOT_FOUND, detail)
			})?;
			args.extend(["--session".into(), session.into()]);
		}
		if let Some(system) = &open.system {
			args.extend(["--append-system-prompt".into(), system.into()]);
		}
		if self.extensions == Extensions::None {
			args.extend(NOTHING_INSTALLED.map(OsString::from));
		}
		if self.rooms_mcp {
			args.extend(["--extension".into(), self.sessions.join(ROOMS_EXTENSION).into()]);
		}
		Ok(Start {
			program: "pi".into(),
			args,
			cwd: open.cwd.clone(),
			lines: OPENING.iter().map(|(id, name)| command(id, name)).collect(),
		})
	}

	/// Pi's records. Every record this does not name repeats what these say
	/// or carries nothing a client shows. Pi's exit status says nothing of a
	/// failed model call, so failures come from the stream: an assistant
	/// message that ended in error, or a retry that gave up. A retry begins
	/// with `agent_start`. At `agent_settled` Pi has finished every prompt it
	/// took.
	fn read(&mut self, text: &str) -> Out {
		let Some(line) = lines::parse(text) else {
			return Out::default();
		};
		let Some(record) = str_at(&line, "/type").and_then(Record::named) else {
			return Out::default();
		};
		match record {
			Record::Response => self.response(&line),
			Record::Dialog => self.requested(&line),
			Record::AgentStart => {
				self.steers.began();
				self.failed = None;
				Out::events([Event::Working])
			}
			Record::MessageStart => {
				self.ended_message();
				self.steers.inserted(&line)
			}
			Record::MessageEnd => {
				self.ended_message();
				if let Some(refusal) = records::failed(&line) {
					self.failed = Some(refusal);
				}
				Out::default()
			}
			Record::MessageUpdate => {
				let Some(delta) = str_at(&line, "/assistantMessageEvent/delta") else {
					return Out::default();
				};
				match str_at(&line, "/assistantMessageEvent/type") {
					Some("text_delta") => self.chunk("agent_message_chunk", delta),
					Some("thinking_delta") => self.chunk("agent_thought_chunk", delta),
					_ => Out::default(),
				}
			}
			Record::ToolStart => {
				let Some(began) = records::began(&line, &self.dirs) else {
					return Out::default();
				};
				if let Some(key) = str_at(&line, "/toolCallId") {
					self.under_way.insert(key.to_owned(), began.under_way);
				}
				Out::events(began.updates.into_iter().map(Event::Update))
			}
			Record::ToolEnd => {
				let under_way = str_at(&line, "/toolCallId")
					.and_then(|key| self.under_way.remove(key))
					.unwrap_or_default();
				let updates = records::finished(&line, &under_way).unwrap_or_default();
				Out::events(updates.into_iter().map(Event::Update))
			}
			Record::RetryEnd if line.get("success").and_then(Value::as_bool) == Some(false) => {
				let error = str_at(&line, "/finalError").unwrap_or("the model call failed");
				self.failed = Some(records::failure(error));
				Out::default()
			}
			Record::RetryEnd => Out::default(),
			Record::Settled => self.settled(&line),
			Record::Queue => {
				self.steers.listed(&line);
				Out::default()
			}
			Record::ThinkingLevel => {
				self.settings.thinking = str_at(&line, "/level").map(str::to_owned);
				Out::events([Event::Options(self.options())])
			}
		}
	}

	/// A record too long to read whole. A tool's end goes on with its output
	/// cut, and a message's bounds go on with their resets: a message that
	/// long is a tool result's, because an assistant message is bounded by
	/// what a model writes. Every other record the plug reads needs its whole
	/// line, and one it does not read says nothing it needs.
	fn skipped(&mut self, skipped: &Skipped) -> Option<Out> {
		let Some(record) = Record::named(&skipped.text("type")?) else {
			return Some(Out::default());
		};
		match record {
			Record::ToolEnd => {
				let key = skipped.text("toolCallId")?;
				let under_way = self.under_way.remove(&key).unwrap_or_default();
				let failed = skipped.member("isError") == Some("true");
				let updates = records::cut(&key, failed, &under_way);
				Some(Out::events(updates.into_iter().map(Event::Update)))
			}
			Record::MessageStart => {
				// Never a steer: classify bounds a steer's text to 8 KiB and 8
				// files, under 128 KiB JSON-escaped twice.
				self.ended_message();
				self.steers.skipped_start();
				Some(Out::default())
			}
			Record::MessageEnd => {
				self.ended_message();
				Some(Out::default())
			}
			_ => None,
		}
	}

	fn prompt(&mut self, token: u64, text: &str) -> Out {
		self.steers.prompt(token, text)
	}

	fn cancel(&mut self) -> Out {
		self.steers.cancel()
	}

	fn close(&mut self) -> Out {
		self.steers.close()
	}

	/// The model is set by `provider/id`, and the thinking level by name,
	/// each to a value Pi offers.
	fn set(&mut self, token: u64, config: &str, value: &Value) -> Result<Out, Refusal> {
		let value = value.as_str().unwrap_or_default();
		let id = format!("set-{token}");
		let refused = |what: &str| Refusal::new(rpc::INVALID_PARAMS, format!("Pi offers no {what} named {value}"));
		let (line, change) = match config {
			"model" => {
				let models = self.settings.models.as_deref().unwrap_or_default();
				let offered = models.iter().any(|(model, _)| model == value);
				let (provider, model) = value
					.split_once('/')
					.filter(|_| offered)
					.ok_or_else(|| refused("model"))?;
				let line = json!({"id": id, "type": "set_model", "provider": provider, "modelId": model});
				(line, Change::Model)
			}
			"thought_level" => {
				// The new model's levels are unlisted until Pi answers, so no
				// level can be named or refused yet.
				let Some(levels) = self.settings.levels.as_deref() else {
					return Err(Refusal::new(
						rpc::INVALID_REQUEST,
						"Pi is still listing the thinking levels of the model it changed to",
					));
				};
				if !levels.iter().any(|level| level == value) {
					return Err(refused("thinking level"));
				}
				let line = json!({"id": id, "type": "set_thinking_level", "level": value});
				(line, Change::Thinking(value.to_owned()))
			}
			_ => {
				let detail = format!("Pi has no setting {config}");
				return Err(Refusal::new(rpc::INVALID_PARAMS, detail));
			}
		};
		self.sets.insert(id, (token, change));
		Ok(Out::lines([lines::line(&line)]))
	}

	fn answer(&mut self, key: &str, result: Option<&Value>) -> Out {
		match self.dialogs.remove(key) {
			Some(dialog) => Out::lines([records::response(key, dialog, result)]),
			None => Out::default(),
		}
	}

	fn exited(&mut self, code: Option<i32>, stderr: &str) -> Refusal {
		records::exited(code, stderr)
	}
}

impl Pi {
	/// An extension asked its client for something. A dialog is a question
	/// for the client, and a notification is a notice. Every other request
	/// sets something only a terminal shows.
	/// Pi's extension UI requests name the dialog alone, so the agent gives
	/// each the origin of the work under way when it arrives.
	fn requested(&mut self, line: &Value) -> Out {
		if str_at(line, "/method") == Some("notify") {
			let severity = str_at(line, "/notifyType").unwrap_or("info");
			let notice = str_at(line, "/message")
				.filter(|message| !message.is_empty())
				.map(|message| json!({"sessionUpdate": "notice", "severity": severity, "title": message}));
			return Out::events(notice.map(Event::Update));
		}
		let (Some(id), Some((dialog, params))) = (str_at(line, "/id"), records::question(line)) else {
			return Out::default();
		};
		self.dialogs.insert(id.to_owned(), dialog);
		Out::events([Event::Ask {
			key: id.to_owned(),
			method: "elicitation/create".into(),
			params,
		}])
	}
}

/// Why a close refuses a prompt Pi did not insert.
fn withdrawn() -> Refusal {
	Refusal::new(
		rpc::REQUEST_CANCELLED,
		"the session closed before Pi inserted the prompt",
	)
}

/// A command Pi answers under `id`.
fn command(id: &str, name: &str) -> String {
	lines::line(&json!({"id": id, "type": name}))
}

/// A model Pi names, as `provider/id`. Pi's agent holds a placeholder of
/// provider `unknown` until a model is chosen, which is no model.
fn model(model: Option<&Value>) -> Option<String> {
	let model = model?;
	let provider = str_at(model, "/provider").filter(|provider| *provider != "unknown")?;
	Some(format!("{provider}/{}", str_at(model, "/id")?))
}

#[cfg(test)]
mod tests;
