//! The adapter's agent: the agent side of the one ACP profile the bot
//! speaks, which is version 2 with the proposals the bot adopts. A client
//! gives each session its system prompt, a prompt steers work under way by
//! prompt delivery's `steer`, and an error names its class by the error
//! classification proposal. Work names the prompt it came from, as a shared
//! session asks (`work_origins`). The agent holds one session, keeps the
//! protocol's state for it, and hands each request to its plug. It does no
//! I/O: it answers each line with the lines to write and the harness to
//! start.
use super::plug::{Event, Open, Out, Plug, Start, Stop};
use crate::bot::harness::{
	Skipped,
	acp::{
		answer_delivery,
		rpc::{self, Message, Refusal},
		work_origins,
	},
	lines::{self, str_at},
};
use serde_json::{Value, json};
use std::collections::BTreeMap;

/// The protocol version the agent speaks.
const VERSION: u64 = 2;

pub struct Agent<P> {
	plug: P,
	/// The plug's name, which the agent's `info` carries.
	name: &'static str,
	stage: Stage,
	/// The last token, request id, or message number the agent gave out.
	given: u64,
	/// The prompts the harness has not inserted or refused, by token.
	prompts: BTreeMap<u64, Prompt>,
	/// The setting changes under way: the request each answers, by token.
	sets: BTreeMap<u64, Value>,
	/// The plug's key for each request the agent asked the client, by the
	/// request's id.
	asks: BTreeMap<u64, String>,
	/// The message of the prompt the harness last drew into the work under
	/// way, which every work update and question carries as its origin. The
	/// harness runs one piece of work at a time, so work that begins with no
	/// prompt names no origin until a prompt joins it.
	origin: Option<String>,
	answer_receipts: bool,
}

struct Prompt {
	/// The client's request.
	id: Value,
	/// What the client sent, which the echo repeats.
	content: Value,
}

enum Stage {
	/// Waiting for `initialize`.
	Fresh,
	/// Initialized, and waiting for a session to open.
	Ready,
	/// The harness is starting for the client's request `id`. What the plug
	/// reports before the session opens waits in `held`.
	Opening {
		id: Value,
		resume: Option<String>,
		held: Vec<Event>,
	},
	/// The session is open, and the harness is working or not. While the
	/// client's request `closing` waits, the work stops and every prompt
	/// settles so the session can close.
	Open {
		session: String,
		working: bool,
		closing: Option<Value>,
	},
	/// The client closed the session.
	Closed,
	/// The harness exited, for the reason every later request is refused
	/// with.
	Exited(Refusal),
}

/// What the agent does with one input: lines for the client and for the
/// harness, the harness to start, and whether the session closed.
#[derive(Debug, Default)]
pub struct Turned {
	pub client: Vec<String>,
	pub harness: Vec<String>,
	/// Receipt of this exchange's provider-bound response batch.
	pub answer_receipt: Option<u64>,
	pub start: Option<Start>,
	pub closed: bool,
}

impl<P: Plug> Agent<P> {
	pub fn new(name: &'static str, plug: P) -> Self {
		Self {
			plug,
			name,
			stage: Stage::Fresh,
			given: 0,
			prompts: BTreeMap::new(),
			sets: BTreeMap::new(),
			asks: BTreeMap::new(),
			origin: None,
			answer_receipts: false,
		}
	}

	pub fn answer_receipts(&self) -> bool {
		self.answer_receipts
	}

	/// One line the client wrote.
	pub fn client(&mut self, line: &str) -> Turned {
		let mut turned = Turned::default();
		match rpc::parse(line) {
			Some(Message::Request { id, method, params }) => self.request(id, &method, &params, &mut turned),
			Some(Message::Notification { method, params }) if method == "session/cancel" => {
				if self.names(&params) && !self.closing() {
					self.withdraw(true, &mut turned);
					let out = self.plug.cancel();
					self.absorb(out, &mut turned);
				}
			}
			Some(Message::Response { id, outcome }) => {
				if let Some(key) = self.asks.remove(&id) {
					let mut result = outcome.ok();
					if self.answer_receipts
						&& let Some(result) = &mut result
					{
						turned.answer_receipt = answer_delivery::take_mark(result);
					}
					let out = self.plug.answer(&key, result.as_ref());
					self.absorb(out, &mut turned);
				}
			}
			// A client's `$/cancel_request` withdrawing a prompt or a setting
			// change is not acted on, which the protocol allows: a plug hands
			// each prompt to its harness at once and no harness takes back one
			// prompt alone, and Pi takes no setting change back, so the
			// request is answered as the harness settles it.
			Some(Message::Notification { .. } | Message::Unread(_)) => {}
			None => turned.client.extend(rpc::unreadable(line)),
		}
		turned
	}

	/// One line the harness wrote.
	pub fn harness(&mut self, line: &str) -> Turned {
		let mut turned = Turned::default();
		let out = self.plug.read(line);
		self.absorb(out, &mut turned);
		turned
	}

	/// A line the harness wrote too long to read, or `None` when the plug
	/// cannot go on without it.
	pub fn skipped(&mut self, skipped: &Skipped) -> Option<Turned> {
		let out = self.plug.skipped(skipped)?;
		let mut turned = Turned::default();
		self.absorb(out, &mut turned);
		Some(turned)
	}

	/// The harness exited. What waits on it fails with the reason the plug
	/// gives, and the session closes.
	pub fn exited(&mut self, code: Option<i32>, stderr: &str) -> Turned {
		let refusal = self.plug.exited(code, stderr);
		self.failed(refusal)
	}

	/// The harness is gone for `refusal`: it did not start, or it exited.
	/// Work under way fails with it, or ends cancelled when the session was
	/// closing, and every later request for the session is refused with it.
	pub fn failed(&mut self, refusal: Refusal) -> Turned {
		let mut turned = Turned::default();
		self.withdraw(false, &mut turned);
		match std::mem::replace(&mut self.stage, Stage::Exited(refusal.clone())) {
			Stage::Opening { id, .. } => turned.client.push(rpc::refused(&id, &refusal)),
			Stage::Open {
				session,
				working,
				closing,
			} => {
				let stop = match closing {
					Some(_) => Stop::Cancelled,
					None => Stop::Failed(refusal.clone()),
				};
				self.stage = Stage::Open {
					session,
					working,
					closing,
				};
				self.event(Event::Idle(stop), &mut turned);
				self.refuse_waiting(&refusal, &mut turned);
				self.settle(&mut turned);
				if !matches!(self.stage, Stage::Closed) {
					self.stage = Stage::Exited(refusal.clone());
				}
			}
			Stage::Closed => self.stage = Stage::Closed,
			Stage::Fresh | Stage::Ready | Stage::Exited(_) => {}
		}
		self.refuse_waiting(&refusal, &mut turned);
		turned.closed = true;
		turned
	}

	/// Refuse each prompt and setting change that waits on the harness.
	fn refuse_waiting(&mut self, refusal: &Refusal, turned: &mut Turned) {
		let waiting = std::mem::take(&mut self.prompts).into_values().map(|prompt| prompt.id);
		let waiting = waiting.chain(std::mem::take(&mut self.sets).into_values());
		turned.client.extend(waiting.map(|id| rpc::refused(&id, refusal)));
	}

	fn request(&mut self, id: Value, method: &str, params: &Value, turned: &mut Turned) {
		match method {
			"initialize" if matches!(self.stage, Stage::Fresh) => self.initialize(id, params, turned),
			"initialize" => refuse(turned, &id, rpc::INVALID_REQUEST, "the adapter is initialized"),
			"session/new" | "session/resume" if matches!(self.stage, Stage::Ready) => {
				self.open(id, method, params, turned);
			}
			"session/new" | "session/resume" => {
				refuse(
					turned,
					&id,
					rpc::INVALID_REQUEST,
					"the adapter opens one session after it is initialized",
				);
			}
			"session/close" => self.close(id, params, turned),
			"session/prompt" | "session/set_config_option" => match &self.stage {
				Stage::Exited(refusal) => turned.client.push(rpc::refused(&id, refusal)),
				Stage::Open { closing: Some(_), .. } => {
					refuse(turned, &id, rpc::INVALID_REQUEST, "the session is closing");
				}
				Stage::Open { .. } if !self.names(params) => {
					let data = json!({"sessionId": params.get("sessionId")});
					let error = json!({"code": rpc::RESOURCE_NOT_FOUND,
						"message": "the adapter holds no such session", "data": data});
					turned
						.client
						.push(lines::line(&json!({"jsonrpc": "2.0", "id": id, "error": error})));
				}
				Stage::Open { .. } if method == "session/prompt" => self.prompt(id, params, turned),
				Stage::Open { .. } => self.set(id, params, turned),
				Stage::Fresh | Stage::Ready | Stage::Opening { .. } | Stage::Closed => {
					refuse(turned, &id, rpc::INVALID_REQUEST, "no session is open");
				}
			},
			_ => refuse(
				turned,
				&id,
				rpc::METHOD_NOT_FOUND,
				&format!("the adapter offers no {method}"),
			),
		}
	}

	/// Agree on the protocol version: the agent's, when the client speaks it
	/// or a later one. What the agent offers is sessions that take the
	/// client's system prompt and prompts that steer work under way.
	fn initialize(&mut self, id: Value, params: &Value, turned: &mut Turned) {
		let Some(requested) = params.get("protocolVersion").and_then(Value::as_u64) else {
			return refuse(
				turned,
				&id,
				rpc::INVALID_PARAMS,
				"initialize names its protocol version",
			);
		};
		if requested < VERSION {
			let error = json!({"code": rpc::UNSUPPORTED_VERSION,
				"message": format!("the adapter speaks ACP version {VERSION}, which is above {requested}"),
				"data": {"requested": requested, "supported": [VERSION]}});
			turned
				.client
				.push(lines::line(&json!({"jsonrpc": "2.0", "id": id, "error": error})));
			return;
		}
		self.stage = Stage::Ready;
		let mut result = json!({
			"protocolVersion": VERSION,
			"info": {"name": format!("rooms-bot adapter {}", self.name), "version": env!("CARGO_PKG_VERSION")},
			"capabilities": {"session": {"systemPrompt": {}, "prompt": {"delivery": {"steer": {}}}}},
		});
		work_origins::offer(&mut result);
		self.answer_receipts = answer_delivery::offered(params);
		if self.answer_receipts {
			answer_delivery::offer(&mut result);
		}
		turned.client.push(rpc::result(&id, result));
	}

	/// Close the session the agent holds. The plug stops the work under way
	/// and refuses as cancelled each prompt the harness has not inserted, a
	/// request the agent asked the client is withdrawn, and the close is
	/// answered once the work is idle and every prompt settled. A close of
	/// the session being resumed cancels the resume. Closing a session the
	/// agent does not hold succeeds, as the protocol asks.
	fn close(&mut self, id: Value, params: &Value, turned: &mut Turned) {
		if let Stage::Opening {
			resume: Some(resume), ..
		} = &self.stage
			&& str_at(params, "/sessionId") == Some(resume.as_str())
			&& let Stage::Opening { id: opening, .. } = std::mem::replace(&mut self.stage, Stage::Closed)
		{
			let detail = "the session closed before it opened";
			turned.client.push(rpc::error(&opening, rpc::REQUEST_CANCELLED, detail));
			turned.client.push(rpc::result(&id, json!({})));
			turned.closed = true;
			return;
		}
		if !self.names(params) {
			turned.client.push(rpc::result(&id, json!({})));
			return;
		}
		if self.closing() {
			return refuse(turned, &id, rpc::INVALID_REQUEST, "the session is closing");
		}
		self.withdraw(true, turned);
		if let Stage::Open { closing, .. } = &mut self.stage {
			*closing = Some(id);
		}
		let out = self.plug.close();
		self.absorb(out, turned);
	}

	/// Answer the close that waits, once the work is idle and every prompt
	/// settled.
	fn settle(&mut self, turned: &mut Turned) {
		if !self.prompts.is_empty()
			|| !matches!(
				self.stage,
				Stage::Open {
					working: false,
					closing: Some(_),
					..
				}
			) {
			return;
		}
		if let Stage::Open { closing: Some(id), .. } = std::mem::replace(&mut self.stage, Stage::Closed) {
			turned.client.push(rpc::result(&id, json!({})));
			turned.closed = true;
		}
	}

	/// Whether a close waits for the work it cancelled.
	fn closing(&self) -> bool {
		matches!(self.stage, Stage::Open { closing: Some(_), .. })
	}

	/// Withdraw each request the agent asked the client that still waits,
	/// because the work it belongs to stopped. While the harness runs, the
	/// plug hears each as declined.
	fn withdraw(&mut self, harness_runs: bool, turned: &mut Turned) {
		for (id, key) in std::mem::take(&mut self.asks) {
			let params = json!({"requestId": id});
			turned.client.push(rpc::notification("$/cancel_request", params));
			if harness_runs {
				let out = self.plug.answer(&key, None);
				self.absorb(out, turned);
			}
		}
	}

	/// Start the harness for the session the client asked for. The agent
	/// appends the system prompt to the harness's own instructions, and a
	/// resumed session names the one to continue.
	fn open(&mut self, id: Value, method: &str, params: &Value, turned: &mut Turned) {
		let Some(cwd) = str_at(params, "/cwd") else {
			return refuse(turned, &id, rpc::INVALID_PARAMS, "a session needs its cwd");
		};
		let system = match params.get("systemPrompt") {
			None | Some(Value::Null) => None,
			Some(system) if str_at(system, "/mode") == Some("append") => {
				let blocks = system.get("content").and_then(Value::as_array);
				Some(lines::texts(blocks.into_iter().flatten()))
			}
			Some(_) => {
				return refuse(turned, &id, rpc::INVALID_PARAMS, "the adapter appends a system prompt");
			}
		};
		let resume = match (method, str_at(params, "/sessionId")) {
			("session/resume", None) => {
				return refuse(turned, &id, rpc::INVALID_PARAMS, "a resume names its session");
			}
			("session/resume", Some(session)) => Some(session.to_owned()),
			_ => None,
		};
		let open = Open {
			cwd: cwd.into(),
			system,
			resume: resume.clone(),
		};
		match self.plug.start(&open) {
			Err(refusal) => turned.client.push(rpc::refused(&id, &refusal)),
			Ok(start) => {
				turned.start = Some(start);
				self.stage = Stage::Opening {
					id,
					resume,
					held: Vec::new(),
				};
			}
		}
	}

	/// Hand the harness a prompt. It takes text only, as the agent offers no
	/// other content, and a delivery other than `steer` is refused.
	fn prompt(&mut self, id: Value, params: &Value, turned: &mut Turned) {
		if let Some(delivery) = str_at(params, "/delivery").filter(|delivery| *delivery != "steer") {
			let detail = format!("the adapter delivers no prompt as {delivery}");
			return refuse(turned, &id, rpc::INVALID_PARAMS, &detail);
		}
		let content = params.get("prompt").cloned().unwrap_or(Value::Null);
		let blocks = content.as_array().map(Vec::as_slice).unwrap_or_default();
		if blocks.is_empty() || blocks.iter().any(|block| str_at(block, "/type") != Some("text")) {
			return refuse(turned, &id, rpc::INVALID_PARAMS, "the adapter takes a prompt of text");
		}
		let text = lines::texts(blocks);
		let token = self.give();
		self.prompts.insert(token, Prompt { id, content });
		let out = self.plug.prompt(token, &text);
		self.absorb(out, turned);
	}

	fn set(&mut self, id: Value, params: &Value, turned: &mut Turned) {
		let (Some(config), Some(value)) = (str_at(params, "/configId"), params.get("value")) else {
			return refuse(
				turned,
				&id,
				rpc::INVALID_PARAMS,
				"a setting change names its setting and value",
			);
		};
		let token = self.give();
		match self.plug.set(token, config, value) {
			Err(refusal) => turned.client.push(rpc::refused(&id, &refusal)),
			Ok(out) => {
				self.sets.insert(token, id);
				self.absorb(out, turned);
			}
		}
	}

	fn absorb(&mut self, out: Out, turned: &mut Turned) {
		turned.harness.extend(out.lines);
		for event in out.events {
			self.event(event, turned);
		}
		self.settle(turned);
	}

	fn event(&mut self, event: Event, turned: &mut Turned) {
		if let Stage::Opening { held, .. } = &mut self.stage
			&& !matches!(event, Event::Opened { .. } | Event::NotOpened(_))
		{
			held.push(event);
			return;
		}
		match event {
			Event::Opened { session, options } => self.opened(session, options, turned),
			Event::NotOpened(refusal) => {
				if let Stage::Opening { id, .. } = std::mem::replace(&mut self.stage, Stage::Closed) {
					turned.client.push(rpc::refused(&id, &refusal));
					turned.closed = true;
				}
			}
			Event::Options(options) => {
				self.update(
					json!({"sessionUpdate": "config_option_update", "configOptions": options}),
					turned,
				);
			}
			Event::Update(mut update) => {
				if let Some(origin) = &self.origin {
					work_origins::name(&mut update, origin);
				}
				self.update(update, turned);
			}
			Event::Taken(token) => {
				let Some(prompt) = self.prompts.remove(&token) else {
					return;
				};
				let message = format!("u{token}");
				let echo = json!({"sessionUpdate": "user_message", "messageId": message, "content": prompt.content});
				self.update(echo, turned);
				turned
					.client
					.push(rpc::result(&prompt.id, json!({"messageId": message})));
				self.origin = Some(message);
				self.working(turned);
			}
			Event::Refused(token, refusal) => {
				if let Some(prompt) = self.prompts.remove(&token) {
					turned.client.push(rpc::refused(&prompt.id, &refusal));
				}
			}
			Event::Working => self.working(turned),
			Event::Idle(stop) => self.idle(stop, turned),
			Event::Ask { key, method, params } => self.ask(key, method, params, turned),
			Event::Settled(token, outcome) => {
				let Some(id) = self.sets.remove(&token) else {
					return;
				};
				turned.client.push(match outcome {
					Ok(options) => rpc::result(&id, json!({"configOptions": options})),
					Err(refusal) => rpc::refused(&id, &refusal),
				});
			}
		}
	}

	/// The session opened. A resumed session reports that it is idle before
	/// the answer, and what waited is sent after it.
	fn opened(&mut self, session: String, options: Value, turned: &mut Turned) {
		let Stage::Opening { id, resume, held } = std::mem::replace(&mut self.stage, Stage::Closed) else {
			return;
		};
		if resume.as_ref().is_some_and(|asked| asked != &session) {
			// Only a confirmed missing session invalidates the saved ID.
			refuse(
				turned,
				&id,
				rpc::INTERNAL_ERROR,
				"the harness opened a different session",
			);
			turned.closed = true;
			return;
		}
		self.stage = Stage::Open {
			session: session.clone(),
			working: false,
			closing: None,
		};
		let mut answer = json!({"configOptions": options});
		if resume.is_some() {
			self.update(json!({"sessionUpdate": "state_update", "state": "idle"}), turned);
		} else {
			answer["sessionId"] = Value::String(session);
		}
		turned.client.push(rpc::result(&id, answer));
		for event in held {
			self.event(event, turned);
		}
	}

	fn working(&mut self, turned: &mut Turned) {
		if let Stage::Open {
			working: working @ false,
			..
		} = &mut self.stage
		{
			*working = true;
			self.update(json!({"sessionUpdate": "state_update", "state": "running"}), turned);
		}
	}

	/// The work ended.
	fn idle(&mut self, stop: Stop, turned: &mut Turned) {
		let Stage::Open {
			working: working @ true,
			..
		} = &mut self.stage
		else {
			return;
		};
		*working = false;
		self.origin = None;
		let mut update = json!({"sessionUpdate": "state_update", "state": "idle"});
		match stop {
			Stop::EndTurn => update["stopReason"] = json!("end_turn"),
			Stop::Cancelled => update["stopReason"] = json!("cancelled"),
			Stop::Failed(refusal) => {
				update["stopReason"] = json!("error");
				update["error"] = refusal.error();
			}
		}
		self.update(update, turned);
	}

	/// Ask the client for the harness. Once the session is closing, the
	/// harness hears the question declined at once, so its work can stop.
	fn ask(&mut self, key: String, method: &str, mut params: Value, turned: &mut Turned) {
		let Stage::Open {
			session, closing: None, ..
		} = &self.stage
		else {
			let out = self.plug.answer(&key, None);
			return self.absorb(out, turned);
		};
		params["sessionId"] = Value::String(session.clone());
		if let Some(origin) = &self.origin {
			work_origins::name(&mut params, origin);
		}
		let id = self.give();
		self.asks.insert(id, key);
		turned.client.push(rpc::request(id, method, params));
	}

	fn update(&mut self, update: Value, turned: &mut Turned) {
		if let Stage::Open { session, .. } = &self.stage {
			let params = json!({"sessionId": session, "update": update});
			turned.client.push(rpc::notification("session/update", params));
		}
	}

	/// Whether a request names the open session.
	fn names(&self, params: &Value) -> bool {
		matches!(&self.stage, Stage::Open { session, .. } if str_at(params, "/sessionId") == Some(session))
	}

	fn give(&mut self) -> u64 {
		self.given += 1;
		self.given
	}
}

fn refuse(turned: &mut Turned, id: &Value, code: i64, message: &str) {
	turned.client.push(rpc::error(id, code, message));
}

#[cfg(test)]
mod tests;
