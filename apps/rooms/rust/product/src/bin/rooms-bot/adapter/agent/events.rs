//! What a plug reports, as the agent passes it to the client: the session
//! opening, its state and updates, a prompt taken or refused, a setting
//! settled, and the harness's questions.
use super::super::plug::{Event, Plug, Stop};
use super::{Agent, Held, Stage, Turned};
use crate::bot::harness::{
	acp::rpc::{self, Refusal},
	lines::str_at,
};
use serde_json::{Value, json};

impl<P: Plug> Agent<P> {
	pub(super) fn event(&mut self, event: Event, turned: &mut Turned) {
		if let Stage::Opening { held, .. } = &mut self.stage
			&& Held::holds(&event)
		{
			if let Err(detail) = held.hold(event) {
				self.not_opened(&Refusal::new(rpc::INTERNAL_ERROR, detail), turned);
			}
			return;
		}
		match event {
			Event::Opened {
				session,
				options,
				commands,
			} => self.opened(session, options, commands, turned),
			Event::NotOpened(refusal) => self.not_opened(&refusal, turned),
			Event::Options(options) => {
				self.update(
					json!({"sessionUpdate": "config_option_update", "configOptions": options}),
					turned,
				);
			}
			Event::Update(mut update) => {
				self.origins.update(&mut update);
				self.update(update, turned);
			}
			Event::State(update) => self.state(update, turned),
			Event::ChildUpdate { session, mut update } => {
				self.origins.child(&session, &mut update);
				let params = json!({"sessionId": session, "update": update});
				turned.client.push(rpc::notification("session/update", params));
			}
			Event::Taken(token) => self.taken(token, turned),
			Event::Refused(token, refusal) => {
				if let Some(prompt) = self.prompts.remove(&token) {
					turned.client.push(rpc::refused(&prompt.id, &refusal));
				}
			}
			Event::Working => self.working(turned),
			Event::Idle(stop) => self.idle(stop, turned),
			Event::Ask { key, method, params } => self.ask(key, &method, params, turned),
			Event::Withdrawn(key) => {
				let Some(id) = self.asks.iter().find_map(|(id, asked)| (*asked == key).then_some(*id)) else {
					return;
				};
				self.asks.remove(&id);
				turned
					.client
					.push(rpc::notification("$/cancel_request", json!({"requestId": id})));
			}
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

	/// The harness took the prompt of `token`, which joins the work under way
	/// as the message `u<token>`. The answer names that message before the
	/// echo of the prompt, so the client knows the echo as its prompt's. Work
	/// begins here for a plug that reports no state of its own.
	fn taken(&mut self, token: u64, turned: &mut Turned) {
		let Some(prompt) = self.prompts.remove(&token) else {
			return;
		};
		let message = format!("u{token}");
		turned
			.client
			.push(rpc::result(&prompt.id, json!({"messageId": message})));
		let echo = json!({"sessionUpdate": "user_message", "messageId": message, "content": prompt.content});
		self.update(echo, turned);
		self.origins.take(message);
		if !self.plug.reports_state() {
			self.working(turned);
		}
	}

	/// The session did not open for `refusal`, which the client's request to
	/// open it is refused with, and the adapter closes.
	fn not_opened(&mut self, refusal: &Refusal, turned: &mut Turned) {
		if let Stage::Opening { id, .. } = std::mem::replace(&mut self.stage, Stage::Closed) {
			turned.client.push(rpc::refused(&id, refusal));
			turned.closed = true;
		}
	}

	/// The session opened. A resumed session reports its state before the
	/// answer, as the harness reported it or else as idle, and so does what
	/// the harness reported about the session as it resumed. What else
	/// waited is sent after the answer.
	fn opened(&mut self, session: String, options: Value, commands: Option<Value>, turned: &mut Turned) {
		let Stage::Opening { id, resume, held } = std::mem::replace(&mut self.stage, Stage::Closed) else {
			return;
		};
		if resume.as_ref().is_some_and(|asked| asked != &session) {
			// The answer names the session the harness opened, and the
			// adapter serves no session the client did not ask for.
			turned.client.push(rpc::result(&id, json!({"sessionId": session})));
			turned.closed = true;
			return;
		}
		self.stage = Stage::Open {
			session: session.clone(),
			working: false,
			closing: None,
		};
		let mut answer = json!({});
		if !options.is_null() {
			answer["configOptions"] = options;
		}
		if let Some(commands) = commands {
			answer["availableCommands"] = commands;
		}
		let (before, after): (Vec<Event>, Vec<Event>) = match resume {
			Some(_) => held.events.into_iter().partition(|event| {
				matches!(
					event,
					Event::State(_) | Event::Update(_) | Event::ChildUpdate { .. } | Event::Options(_)
				)
			}),
			None => {
				answer["sessionId"] = Value::String(session);
				(Vec::new(), held.events)
			}
		};
		if resume.is_some() && !before.iter().any(|event| matches!(event, Event::State(_))) {
			self.update(json!({"sessionUpdate": "state_update", "state": "idle"}), turned);
		}
		for event in before {
			self.event(event, turned);
		}
		turned.client.push(rpc::result(&id, answer));
		for event in after {
			self.event(event, turned);
		}
	}

	/// The harness reported its state, which goes to the client as written.
	/// Work is under way while it runs or waits on the client, and ends when
	/// it is idle.
	fn state(&mut self, update: Value, turned: &mut Turned) {
		if let Stage::Open { working, .. } = &mut self.stage {
			match str_at(&update, "/state") {
				Some("running" | "requires_action") => *working = true,
				Some("idle") => {
					*working = false;
					self.origins.idle();
				}
				_ => {}
			}
		}
		self.update(update, turned);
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
		self.origins.idle();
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
		let child = match str_at(&params, "/sessionId") {
			Some(named) if named != session => Some(named.to_owned()),
			Some(_) => None,
			None => {
				params["sessionId"] = Value::String(session.clone());
				None
			}
		};
		self.origins.ask(child.as_deref(), &mut params);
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
}
