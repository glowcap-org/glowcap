//! How `rooms-bot-scripted-agent` opens, resumes, and reports its session,
//! and the settings it offers. Every switch here is a file in the working
//! directory, since a session opens before any prompt carries a directive.
//!
//! A new or resumed session reports one setting, `model`, whose choices are
//! `small` and `large`, a `review` command, and its context use. An opening
//! that asks for a `mode` setting opens in that mode and reports it among
//! its settings. `opened.txt` names how the last opening went (`new` or
//! `resume <id>`), `opens.log` gains a line per opening as `new <id>` or
//! `resume <id>`, and `settings.txt` holds the system prompt it carried.
//!
//! Each `session/resume` appends the session it asks for to `resumes.log`.
//! A `slow-resume` file holds the whole seconds the agent waits before it
//! answers one. A `refuse-resume` file makes it answer with an error: an
//! empty file as an adapter does for a session it cannot find (`-32002`),
//! and a file holding a number with that error code, as an adapter does when
//! its agent will not start. A `hold-resume` file leaves it unanswered and
//! writes `resume-held`, so the session never opens. A `mismatch-resume`
//! file makes the answer name another session, and a `quiet-resume` file
//! makes it report only the `mode` it opened in, which the bot's adapter
//! requires and keeps from the bot, and nothing else. A resumed session's
//! state is reported before the answer.
//!
//! A setting change is appended to `set.log` as the setting's id and its
//! value as JSON, and answered with the settings it leaves, or refused for a
//! value not offered. A `lose-set-answer` file makes the agent exit after
//! taking a change. A `small-only` file offers only `small` and refuses
//! `large`, and a `current-model-only` file withdraws the other model from
//! the menu when `steps-then-wait:` resumes.
use super::{Agent, answer, append, error_with, write};
use serde_json::{Value, json};
use std::time::Duration;

/// The code an adapter answers a resume of a session it cannot find with.
const NOT_FOUND: i64 = -32002;

impl Agent {
	/// Open a new session, whose id names this start of the agent.
	pub(super) fn open(&mut self, id: &Value, params: &Value) {
		self.session = format!("fa4e0000-0000-4000-8000-{:012x}", self.run);
		write(&self.dir.join("opened.txt"), "new");
		append(&self.dir.join("opens.log"), &format!("new {}", self.session));
		self.record_settings(params);
		answer(id, json!({"sessionId": self.session, "configOptions": self.options()}));
		self.reported();
	}

	/// Resume the session `params` names, as the switches in the working
	/// directory direct.
	pub(super) fn resume(&mut self, id: &Value, params: &Value) {
		let asked = params["sessionId"].as_str().unwrap_or_default();
		append(&self.dir.join("resumes.log"), asked);
		if let Ok(seconds) = std::fs::read_to_string(self.dir.join("slow-resume")) {
			match seconds.trim().parse() {
				Ok(seconds) => std::thread::sleep(Duration::from_secs(seconds)),
				Err(error) => super::directives::fail("slow-resume holds whole seconds", error),
			}
		}
		if let Ok(refusal) = std::fs::read_to_string(self.dir.join("refuse-resume")) {
			return match refusal.trim().parse::<i64>() {
				Ok(code) => error_with(id, code, "the adapter could not start its agent"),
				Err(_) => error_with(id, NOT_FOUND, "no such session"),
			};
		}
		if self.dir.join("hold-resume").exists() {
			return write(&self.dir.join("resume-held"), "");
		}
		self.session = asked.to_owned();
		write(&self.dir.join("opened.txt"), &format!("resume {}", self.session));
		append(&self.dir.join("opens.log"), &format!("resume {}", self.session));
		self.record_settings(params);
		self.state(json!({"state": "idle"}));
		let quiet = self.dir.join("quiet-resume").exists();
		let options = if quiet {
			Value::Array(self.mode_option().into_iter().collect())
		} else {
			self.options()
		};
		let mut resumed = json!({"configOptions": options});
		if self.dir.join("mismatch-resume").exists() {
			resumed["sessionId"] = json!("different-session");
		}
		answer(id, resumed);
		if !quiet {
			self.reported();
		}
	}

	/// Take a change of the `model` setting, logged to `set.log`.
	pub(super) fn set_option(&mut self, id: &Value, params: &Value) {
		append(
			&self.dir.join("set.log"),
			&format!(
				"{} {}",
				params["configId"].as_str().unwrap_or_default(),
				params["value"]
			),
		);
		match params["value"].as_str() {
			Some(value @ ("small" | "large"))
				if params["configId"] == "model" && (value == "small" || !self.small_only()) =>
			{
				self.model = value.to_owned();
				if self.dir.join("lose-set-answer").exists() {
					super::crash();
				}
				answer(id, json!({"configOptions": self.options()}));
			}
			_ => error_with(id, NOT_FOUND, "no such value"),
		}
	}

	/// What an opened or resumed session reports of itself: its commands and
	/// how much of its context it uses.
	fn reported(&mut self) {
		self.update(
			json!({"sessionUpdate": "available_commands_update", "availableCommands": [
			{"name": "review", "description": "Review the changes"}]}),
		);
		self.update(json!({"sessionUpdate": "usage_update", "used": 250, "size": 1000}));
	}

	/// Whether the open session was resumed rather than made new.
	pub(super) fn resumed(&self) -> bool {
		std::fs::read_to_string(self.dir.join("opened.txt")).is_ok_and(|opened| opened.starts_with("resume"))
	}

	/// The system prompt an opening request carried, kept in `settings.txt`,
	/// and the `mode` it asked for.
	fn record_settings(&mut self, params: &Value) {
		self.prompts = 0;
		let system = params
			.pointer("/systemPrompt/content/0/text")
			.and_then(Value::as_str)
			.unwrap_or_default();
		write(&self.dir.join("settings.txt"), system);
		let asked = params["configOptions"].as_array().into_iter().flatten();
		self.mode = asked
			.filter(|option| option["configId"] == "mode")
			.find_map(|option| option["value"].as_str())
			.map(str::to_owned);
	}

	fn small_only(&self) -> bool {
		self.dir.join("small-only").exists()
	}

	/// The session's settings.
	pub(super) fn options(&self) -> Value {
		let mut models = vec![json!({"value": "small", "name": "Small"})];
		if !self.small_only() {
			models.push(json!({"value": "large", "name": "Large"}));
		}
		let model = json!({"configId": "model", "name": "Model", "category": "model", "type": "select",
			"currentValue": self.model, "options": models});
		Value::Array([model].into_iter().chain(self.mode_option()).collect())
	}

	/// The `mode` setting, when the opening asked for one.
	fn mode_option(&self) -> Option<Value> {
		self.mode.as_ref().map(|mode| {
			json!({"configId": "mode", "name": "Mode", "category": "mode", "type": "select",
				"currentValue": mode, "options": [{"value": mode, "name": mode}]})
		})
	}
}
