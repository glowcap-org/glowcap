//! The relay of a published ACP adapter, such as Claude Code's or Codex's,
//! run as its own process for one session. The relay speaks the adapter's
//! ACP version 2: it hands on the client's capabilities and MCP servers,
//! opens or resumes the session with the bot's instructions and the
//! [`Launch`] its agent's module built, and gives each prompt as one text
//! block, which steers work under way where the adapter offers that.
//!
//! An adapter skips a setting it refuses at open without an error, so the
//! session opens only when its answer reports the permission mode the
//! launch asked for as current. The mode is the launch's alone: the relay
//! refuses to change it and leaves it out of every report of settings it
//! hands on, so no reader of the session is offered it. A confined launch
//! keeps the adapter's `agent` setting the same way, and hands on none of
//! the commands the adapter offers.
//!
//! An internal error that ends a prompt or a turn names its class as the
//! launch's `failures` reads it from the adapter's error.
//!
//! The adapter's echo of a prompt says the prompt joined the work, as
//! [`echoes`] ties it. The agent writes an echo of its own, so the
//! adapter's is dropped. State, updates, and requests pass on as the
//! adapter wrote them, and an update of a child session the adapter
//! announced keeps that session's id.
mod asks;
mod echoes;
mod launch;

use super::plug::{Event, NO_SERVERS, Open, Out, Plug, Start, Stop};
use super::plug::{System, SystemMode};
use crate::bot::harness::{
	Skipped,
	acp::{
		self,
		bounds::{Children, runs},
		handshake::{self, Offers},
		reported,
		rpc::{self, Message, Refusal},
	},
	lines::{self, str_at},
};
use asks::Asks;
use echoes::{Echo, Echoes};
use launch::{AGENT, MODE, unconfirmed};
pub use launch::{Launch, MODE_IS_THE_OPERATORS, NO_AGENT, UPDATE_THE_ADAPTER};
use serde_json::{Value, json};
use std::collections::BTreeMap;

/// The title of the warning a notification too long to read leaves.
const SKIPPED_UPDATE: &str = "An update from the agent was too long to read and was skipped.";

pub struct Published {
	/// How the adapter runs, or why it cannot hold the run asked.
	launch: Result<Launch, String>,
	stage: Stage,
	/// The id of the plug's next request.
	next: u64,
	/// The plug's requests the adapter has not answered, by id.
	waiting: BTreeMap<u64, Waiting>,
	/// What the adapter's answer to `initialize` offers.
	offers: Offers,
	/// Whether the adapter last reported work under way.
	working: bool,
	/// The child sessions the adapter announced, at a child or the root, and
	/// whether each one's work runs, as its own state or its parent's last
	/// said. A forgotten or refused child's update is dropped.
	children: Children<bool>,
	echoes: Echoes,
	/// The adapter's requests the client has not answered.
	asks: Asks,
}

enum Stage {
	/// Waiting for the agent to start the adapter.
	Fresh,
	/// `initialize` is in flight, and the session waits to open.
	Initializing(Pending),
	/// The session request is in flight, asking for `mode`, and `withheld`
	/// says what the operator can do when the answer does not report it.
	Opening {
		resume: Option<String>,
		mode: &'static str,
		withheld: &'static str,
	},
	Open {
		session: String,
	},
	/// The session closed or did not open.
	Closed,
}

/// The session the agent asked for, until the adapter is initialized.
struct Pending {
	cwd: String,
	system: Option<System>,
	resume: Option<String>,
	servers: Value,
}

/// What an answer of the adapter settles. [`Echoes`] keeps the token of
/// each prompt.
enum Waiting {
	Initialize,
	Open,
	Prompt,
	Set(u64),
	Close,
}

impl Published {
	/// A relay of the adapter `launch` runs, or one that refuses every
	/// session with why it cannot.
	pub fn new(launch: Result<Launch, String>) -> Self {
		Self {
			launch,
			stage: Stage::Fresh,
			next: 0,
			waiting: BTreeMap::new(),
			offers: Offers::default(),
			working: false,
			children: Children::default(),
			echoes: Echoes::default(),
			asks: Asks::default(),
		}
	}

	/// A request line that waits for `waiting`, and the id its answer names.
	fn request(&mut self, method: &str, params: Value, waiting: Waiting) -> (u64, String) {
		let id = self.next;
		self.next += 1;
		self.waiting.insert(id, waiting);
		(id, rpc::request(id, method, params))
	}

	/// Whether the launch is confined.
	fn confined(&self) -> bool {
		self.launch.as_ref().is_ok_and(|launch| launch.confined)
	}

	/// Whether the relay hands on the commands the adapter offers, as it
	/// opens the session and as it lists them later. A confined launch hands
	/// on none.
	fn hands_on_commands(&self) -> bool {
		!self.confined()
	}

	/// The settings `options` reports without those no reader of the session
	/// is offered.
	fn offered(&self, options: Value) -> Value {
		launch::offered(options, self.confined())
	}

	/// Write the class the launch reads of an adapter's `error`.
	fn classify(&self, error: &mut Value) {
		if let Ok(launch) = &self.launch {
			launch.classify(error);
		}
	}

	/// The open session's id.
	fn session(&self) -> Option<&str> {
		match &self.stage {
			Stage::Open { session } => Some(session),
			Stage::Fresh | Stage::Initializing(_) | Stage::Opening { .. } | Stage::Closed => None,
		}
	}

	/// Whether `session` is the session the plug holds. Before a resume opens
	/// it is the session asked for, and before a new session opens it is any
	/// session, because the adapter has opened no other.
	fn root(&self, session: Option<&str>) -> bool {
		match &self.stage {
			Stage::Open { session: open } => session == Some(open),
			Stage::Opening { resume, .. } => resume.as_deref().is_none_or(|resume| session == Some(resume)),
			Stage::Fresh | Stage::Initializing(_) | Stage::Closed => false,
		}
	}

	/// The adapter answered `initialize`. The session request follows when
	/// the adapter speaks the bot's version and takes what the session needs.
	fn initialized(&mut self, outcome: Result<Value, Refusal>) -> Out {
		let Stage::Initializing(pending) = std::mem::replace(&mut self.stage, Stage::Closed) else {
			return Out::default();
		};
		let refused = |code: i64, detail: &str| Out::events([Event::NotOpened(Refusal::new(code, detail))]);
		let initialized = match outcome {
			Ok(initialized) => initialized,
			Err(refusal) => return Out::events([Event::NotOpened(refusal)]),
		};
		if let Err(detail) = handshake::version(&initialized) {
			return refused(rpc::UNSUPPORTED_VERSION, &detail);
		}
		self.offers = match Offers::of(&initialized) {
			Ok(offers) => offers,
			Err(detail) => return refused(rpc::INVALID_PARAMS, detail),
		};
		if pending.system.is_some() && !self.offers.system_prompt {
			return refused(rpc::INVALID_PARAMS, handshake::NO_SYSTEM_PROMPT);
		}
		if pending
			.system
			.as_ref()
			.is_some_and(|system| system.mode == SystemMode::Override)
			&& !self.offers.system_override
		{
			return refused(rpc::INVALID_PARAMS, handshake::NO_SYSTEM_OVERRIDE);
		}
		let servers = pending.servers.as_array().is_some_and(|servers| !servers.is_empty());
		if servers && !self.offers.stdio {
			return refused(rpc::INVALID_PARAMS, NO_SERVERS);
		}
		let (mode, withheld, meta) = match &self.launch {
			Ok(launch) => (launch.mode, launch.withheld, launch.meta.clone()),
			Err(reason) => return refused(rpc::INVALID_PARAMS, reason),
		};
		let mut params = json!({"cwd": pending.cwd, "mcpServers": pending.servers,
			"configOptions": [{"configId": MODE, "type": "id", "value": mode}]});
		if let Some(meta) = meta {
			params["_meta"] = meta;
		}
		if let Some(system) = &pending.system {
			params["systemPrompt"] = handshake::system_prompt(&system.text, system.mode == SystemMode::Override);
		}
		let method = match &pending.resume {
			Some(session) => {
				params["sessionId"] = json!(session);
				"session/resume"
			}
			None => "session/new",
		};
		let (_, line) = self.request(method, params, Waiting::Open);
		self.stage = Stage::Opening {
			resume: pending.resume,
			mode,
			withheld,
		};
		Out::lines([line])
	}

	/// The adapter answered the session request. The session opens when
	/// the answer reports the mode asked for as current, and the settings it
	/// reports pass on without the mode.
	fn opened(&mut self, outcome: Result<Value, Refusal>) -> Out {
		let Stage::Opening { resume, mode, withheld } = std::mem::replace(&mut self.stage, Stage::Closed) else {
			return Out::default();
		};
		let opened = match outcome {
			Ok(opened) => opened,
			Err(refusal) => return Out::events([Event::NotOpened(refusal)]),
		};
		let Some(session) = str_at(&opened, "/sessionId").map(str::to_owned).or(resume) else {
			let refusal = Refusal::new(rpc::INTERNAL_ERROR, handshake::NO_SESSION_ID);
			return Out::events([Event::NotOpened(refusal)]);
		};
		let options = opened.get("configOptions").cloned().unwrap_or(Value::Null);
		let reported = options
			.as_array()
			.into_iter()
			.flatten()
			.find(|option| str_at(option, "/configId") == Some(MODE));
		let reported = reported.and_then(|option| str_at(option, "/currentValue"));
		if reported != Some(mode) {
			// The refusal closes the agent, and the session ends with the adapter's process.
			let refusal = Refusal::new(rpc::INVALID_PARAMS, unconfirmed(mode, reported, withheld));
			return Out::events([Event::NotOpened(refusal)]);
		}
		self.stage = Stage::Open {
			session: session.clone(),
		};
		let commands = opened.get("availableCommands").filter(|_| self.hands_on_commands());
		Out::events([Event::Opened {
			session,
			options: self.offered(options),
			commands: commands.cloned(),
		}])
	}

	/// The adapter answered the close. The work the session knows of ends
	/// cancelled, whatever the relay last read of its state, and each prompt
	/// no echo tied is refused as cancelled. The agent ignores the end when
	/// it holds no work.
	fn closed(&mut self) -> Out {
		self.stage = Stage::Closed;
		self.working = false;
		let mut events = vec![Event::Idle(Stop::Cancelled)];
		let cancelled = Refusal::new(rpc::REQUEST_CANCELLED, "the session closed");
		events.extend(self.echoes.abandon(&cancelled));
		Out::events(events)
	}

	/// The adapter answered request `id`, and the lines an echo held are
	/// read again once no answer is waited for to tie it.
	fn answered(&mut self, id: u64, outcome: Result<Value, Refusal>) -> Out {
		match self.waiting.remove(&id) {
			None => Out::default(),
			Some(Waiting::Initialize) => self.initialized(outcome),
			Some(Waiting::Open) => self.opened(outcome),
			// tolerant: a refused close ends the session the same way, because
			// the agent lets the adapter's process go once the close settles.
			Some(Waiting::Close) => self.closed(),
			Some(Waiting::Set(token)) => {
				let outcome = outcome.map(|set| self.offered(set.get("configOptions").cloned().unwrap_or(Value::Null)));
				Out::events([Event::Settled(token, outcome)])
			}
			Some(Waiting::Prompt) => {
				let (events, release) = self.echoes.answered(id, outcome);
				let mut out = Out::events(events);
				out.extend(self.reread(release));
				out
			}
		}
	}

	/// The adapter asks the client something, as the launch rewrites the
	/// request for the agent's module.
	fn asked(&mut self, id: Value, method: String, mut params: Value) -> Out {
		if let Ok(launch) = &self.launch {
			launch.ask(&method, &mut params);
		}
		self.asks.asked(id, method, params)
	}

	/// Remember the child session the session's own `subagent_update`
	/// announces, and note whether its work runs from the state the update
	/// mirrors. A child's own announcement passes on as its update, and
	/// admits no child of its own.
	fn announced(&mut self, update: &Value) {
		if str_at(update, "/sessionUpdate") != Some("subagent_update") {
			return;
		}
		let Some(child) = str_at(update, "/sessionId") else {
			return;
		};
		let reported = runs(update.get("state"));
		// tolerant: a child announced while every child held still runs is
		// refused, and its updates are dropped as a session never announced.
		let _ = self
			.children
			.admit(child, reported.unwrap_or(false), |running| *running);
		self.ran(child, reported);
	}

	/// Note whether the child's work runs, when a state report says.
	fn ran(&mut self, child: &str, reported: Option<bool>) {
		if let (Some(running), Some(held)) = (reported, self.children.get_mut(child)) {
			*held = running;
		}
	}

	/// A `session/update` the adapter wrote as `line`.
	fn updated(&mut self, line: &str, params: Value) -> Out {
		let Value::Object(mut params) = params else {
			return Out::default();
		};
		let Some(update) = params.remove("update") else {
			return Out::default();
		};
		let session = params.get("sessionId").and_then(Value::as_str);
		if !self.root(session) {
			return match session {
				Some(child) if self.children.contains(child) => {
					let session = child.to_owned();
					if str_at(&update, "/sessionUpdate") == Some("state_update") {
						self.ran(&session, runs(Some(&update)));
					}
					Out::events([Event::ChildUpdate { session, update }])
				}
				// An update of a session the adapter never announced belongs
				// to no work of this session.
				_ => Out::default(),
			};
		}
		match str_at(&update, "/sessionUpdate") {
			Some("user_message" | "user_message_chunk") => match self.echoes.echo(str_at(&update, "/messageId")) {
				Echo::Taken(token) => {
					let mut out = Out::events([Event::Taken(token)]);
					let release = self.echoes.released();
					out.extend(self.reread(release));
					out
				}
				Echo::Drop => Out::default(),
				Echo::Relay => Out::events([Event::Update(update)]),
				Echo::Hold => self.hold(line, false),
			},
			Some("state_update") => {
				let mut update = update;
				if let Some(error) = update.get_mut("error") {
					self.classify(error);
				}
				self.state(str_at(&update, "/state"));
				Out::events([Event::State(update)])
			}
			Some("config_option_update") if update.get("configOptions").is_some() => {
				let options = update.get("configOptions").cloned();
				Out::events(options.map(|options| Event::Options(self.offered(options))))
			}
			Some("available_commands_update") if !self.hands_on_commands() => Out::default(),
			Some("subagent_update") => {
				self.announced(&update);
				Out::events([Event::Update(update)])
			}
			_ => Out::events([Event::Update(update)]),
		}
	}

	/// Whether `message` is the adapter's echo of a prompt in the session.
	fn echo(&self, message: &Message) -> bool {
		let Message::Notification { method, params } = message else {
			return false;
		};
		method == "session/update"
			&& self.root(str_at(params, "/sessionId"))
			&& matches!(
				str_at(params, "/update/sessionUpdate"),
				Some("user_message" | "user_message_chunk")
			)
	}

	/// Follow whether work is under way from a state update the relay holds,
	/// so a prompt sent before the update passes on still steers that work.
	fn track(&mut self, message: &Message) {
		let Message::Notification { method, params } = message else {
			return;
		};
		if method == "session/update"
			&& self.root(str_at(params, "/sessionId"))
			&& str_at(params, "/update/sessionUpdate") == Some("state_update")
		{
			self.state(str_at(params, "/update/state"));
		}
	}

	/// Note the adapter's `state`: work is under way while it runs or waits
	/// for an answer, and ends at `idle`.
	fn state(&mut self, state: Option<&str>) {
		match state {
			Some("running" | "requires_action") => self.working = true,
			Some("idle") => self.working = false,
			_ => {}
		}
	}

	/// Hold `line`, a `request` of the adapter's when it is one, behind the
	/// echo that waits. Before the echo of a prompt that starts work, a
	/// request or a line past the bound passes on with what was held. Past
	/// the bound behind an echo no answer named, the prompts that wait fail,
	/// each request of the adapter's that the hold dropped is refused, and
	/// the work under way is cancelled.
	fn hold(&mut self, line: &str, request: bool) -> Out {
		match self.echoes.hold(line, request) {
			Ok(release) => self.reread(release),
			Err(mut dropped) => {
				dropped.extend(self.cancel());
				dropped
			}
		}
	}

	/// The adapter answered with `error` tied to no request, because it could
	/// not read a line the relay sent. Each prompt that waits is refused, and
	/// the work under way is cancelled, as when the hold passes its bound.
	fn unread(&mut self, error: &Refusal) -> Out {
		let refusal = Refusal::new(rpc::INTERNAL_ERROR, rpc::unread(error));
		let mut out = Out::events(self.echoes.abandon(&refusal));
		out.extend(self.cancel());
		let release = self.echoes.released();
		out.extend(self.reread(release));
		out
	}

	/// Read again, in order, the lines a hold let go.
	fn reread(&mut self, release: Vec<String>) -> Out {
		let mut out = Out::default();
		for line in release {
			out.extend(self.read(&line));
		}
		out
	}
}

impl Plug for Published {
	type Launch = Start;
	fn start(&mut self, open: &Open) -> Result<Start, Refusal> {
		let refused = |detail: String| Refusal::new(rpc::INVALID_PARAMS, detail);
		let launch = self.launch.as_ref().map_err(|reason| refused(reason.clone()))?;
		let servers = open.servers.as_array().is_some_and(|servers| !servers.is_empty());
		if servers && !launch.servers {
			return Err(refused(NO_SERVERS.into()));
		}
		acp::text_home(&open.cwd).map_err(refused)?;
		let (program, env, prepare) = (launch.program.clone(), launch.env.clone(), launch.prepare.clone());
		let cwd = open.cwd.to_string_lossy().into_owned();
		let params = json!({"protocolVersion": handshake::VERSION, "info": handshake::info(),
			"capabilities": open.client});
		let (_, line) = self.request("initialize", params, Waiting::Initialize);
		self.stage = Stage::Initializing(Pending {
			cwd,
			system: open.system.clone(),
			resume: open.resume.clone(),
			servers: open.servers.clone(),
		});
		Ok(Start {
			program,
			args: Vec::new(),
			cwd: open.cwd.clone(),
			env,
			prepare,
			lines: vec![line],
		})
	}

	fn read(&mut self, line: &str) -> Out {
		// tolerant: a line that is not JSON-RPC is the adapter's own output,
		// which says nothing to the client.
		let Ok(mut value) = serde_json::from_str::<Value>(line) else {
			return Out::default();
		};
		if value.get("method").is_none()
			&& let Some(error) = value.get_mut("error")
		{
			self.classify(error);
		}
		let Some(message) = rpc::message(value) else {
			return Out::default();
		};
		if !matches!(message, Message::Response { .. } | Message::Unread(_)) && self.echoes.holds(self.echo(&message)) {
			self.track(&message);
			return self.hold(line, matches!(message, Message::Request { .. }));
		}
		match message {
			Message::Response { id, outcome } => self.answered(id, outcome),
			Message::Request { id, method, params } => self.asked(id, method, params),
			Message::Notification { method, params } if method == "session/update" => self.updated(line, params),
			Message::Notification { method, params } if method == "$/cancel_request" => self.asks.withdrawn(&params),
			Message::Unread(refusal) => self.unread(&refusal),
			Message::Notification { .. } => Out::default(),
		}
	}

	/// A session update too long to read leaves a [`SKIPPED_UPDATE`] warning
	/// in the open session, read as though the adapter wrote it so that it
	/// keeps its place among the lines around it, and is lost while no
	/// session is open. A notification of any other method is lost. A
	/// request of the adapter's too long to read is refused by its id, so the
	/// session goes on. A response settles the relay's request it answers as
	/// refused. A response whose id names no request of the relay's ends the
	/// session, because what it answers can never settle, and so does a
	/// request whose id cannot be read.
	fn skipped(&mut self, skipped: &Skipped) -> Option<Out> {
		match (skipped.member("method"), skipped.member("id")) {
			(Some(_), None) => {
				let update = skipped.text("method").is_some_and(|method| method == "session/update");
				let Some(session) = self.session().filter(|_| update) else {
					return Some(Out::default());
				};
				let notice = json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": session,
					"update": {"sessionUpdate": "notice", "severity": "warning", "title": SKIPPED_UPDATE}}});
				Some(self.read(&notice.to_string()))
			}
			(Some(_), Some(id)) => {
				let id = serde_json::from_str::<Value>(id).ok()?;
				Some(Out::lines([rpc::error(
					&id,
					rpc::INVALID_REQUEST,
					rpc::TOO_LONG_REQUEST,
				)]))
			}
			(None, Some(id)) => {
				let id = id.parse::<u64>().ok().filter(|id| self.waiting.contains_key(id))?;
				Some(self.answered(id, Err(Refusal::new(rpc::INTERNAL_ERROR, rpc::TOO_LONG_ANSWER))))
			}
			(None, None) => None,
		}
	}

	fn prompt(&mut self, token: u64, text: &str) -> Out {
		let Some(session) = self.session() else {
			let refusal = Refusal::new(rpc::INVALID_REQUEST, "no session is open");
			return Out::events([Event::Refused(token, refusal)]);
		};
		let mut params = json!({"sessionId": session, "prompt": [{"type": "text", "text": text}]});
		if self.working && self.offers.steer {
			params["delivery"] = json!("steer");
		}
		let (id, line) = self.request("session/prompt", params, Waiting::Prompt);
		self.echoes.sent(id, token, !self.working);
		Out::lines([line])
	}

	fn cancel(&mut self) -> Out {
		let Some(session) = self.session() else {
			return Out::default();
		};
		Out::lines([rpc::notification("session/cancel", json!({"sessionId": session}))])
	}

	fn close(&mut self) -> Out {
		let Some(session) = self.session().map(str::to_owned) else {
			return Out::default();
		};
		let mut out = self.cancel();
		let (_, close) = self.request("session/close", json!({"sessionId": session}), Waiting::Close);
		out.lines.push(close);
		out
	}

	/// The permission mode, and a confined launch's agent, are refused before
	/// anything reaches the adapter.
	fn set(&mut self, token: u64, config: &str, value: &Value) -> Result<Out, Refusal> {
		if config == MODE {
			return Err(Refusal::new(rpc::INVALID_PARAMS, MODE_IS_THE_OPERATORS));
		}
		if config == AGENT && self.confined() {
			return Err(Refusal::new(rpc::INVALID_PARAMS, NO_AGENT));
		}
		let Some(session) = self.session() else {
			return Err(Refusal::new(rpc::INVALID_REQUEST, "no session is open"));
		};
		let params = reported::set_config_option(session, config, value);
		let (_, line) = self.request("session/set_config_option", params, Waiting::Set(token));
		Ok(Out::lines([line]))
	}

	fn answer(&mut self, key: &str, result: Option<&Value>) -> Out {
		self.asks.answer(key, result)
	}

	fn exited(&mut self, code: Option<i32>, stderr: &str) -> Refusal {
		Refusal::new(rpc::INTERNAL_ERROR, lines::exit_detail(code, stderr))
	}

	fn relays_servers(&self) -> bool {
		self.launch.as_ref().is_ok_and(|launch| launch.servers)
	}

	fn reports_state(&self) -> bool {
		true
	}
}

#[cfg(test)]
mod tests;
