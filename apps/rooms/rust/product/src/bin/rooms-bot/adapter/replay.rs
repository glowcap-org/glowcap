//! A recording of Pi read the way a turn reads it: through the Pi plug and
//! the adapter's agent into the bot's own client of the profile, with no
//! process. Pi answers what the plug asks first with the session the
//! recording names, no models, and one thinking level, as Pi with no
//! credential does. A recorded prompt's answer is the answer to the plug's
//! prompt sent in the same order. A recording of `pi --mode json` holds no
//! answers, so its prompt is answered as started before its first line.
use super::{
	agent::{Agent, Turned},
	pi::Pi,
};
use crate::bot::harness::{Exchanged, Permission, Signal, Thread, lines::str_at};
use serde_json::{Value, json};
use std::collections::VecDeque;

/// The signals `thread` reads, by recorded line, once it opened with
/// `prompt` and Pi wrote each line of `recording`. The signals of the
/// opening come with the first line.
pub fn replay(thread: &mut dyn Thread, prompt: &str, recording: &str) -> Vec<Vec<Signal>> {
	let lines: Vec<Value> = recording
		.lines()
		.map(|line| serde_json::from_str(line).unwrap())
		.collect();
	let session = lines
		.iter()
		.find_map(|line| match str_at(line, "/type") {
			Some("session") => str_at(line, "/id"),
			Some("response") => str_at(line, "/data/sessionId"),
			_ => None,
		})
		.expect("a recording names its session");
	let answered = lines.iter().any(|line| str_at(line, "/command") == Some("prompt"));
	let mut pump = Pump {
		agent: Agent::new(
			"pi",
			Pi::new(
				super::Options {
					permission: Permission::Full,
					sessions: Some("/s".into()),
					..super::Options::default()
				},
				None,
			),
		),
		prompts: VecDeque::new(),
		signals: Vec::new(),
	};
	let opening = thread.open("m1", prompt);
	pump.client(thread, opening);
	let state = json!({"id": "state", "type": "response", "command": "get_state", "success": true,
		"data": {"sessionId": session, "model": {"provider": "unknown", "id": "unknown"}, "thinkingLevel": "off"}});
	let models = json!({"id": "models", "type": "response", "command": "get_available_models", "success": true,
		"data": {"models": []}});
	let levels = json!({"id": "levels", "type": "response", "command": "get_available_thinking_levels",
		"success": true, "data": {"levels": ["off"]}});
	for line in [state, models, levels] {
		pump.harness(thread, &line);
	}
	if !answered {
		let started =
			json!({"type": "response", "command": "prompt", "success": true, "data": {"disposition": "started"}});
		pump.harness(thread, &started);
	}
	let mut read = Vec::new();
	for line in lines {
		if str_at(&line, "/command") != Some("get_state") {
			pump.harness(thread, &line);
		}
		read.push(std::mem::take(&mut pump.signals));
	}
	read
}

struct Pump {
	agent: Agent<Pi>,
	/// The ids of the prompts the plug sent that a recorded answer has not
	/// answered, oldest first.
	prompts: VecDeque<String>,
	signals: Vec<Signal>,
}

impl Pump {
	/// Pi wrote `line`. A prompt's answer answers the oldest prompt the plug
	/// sent.
	fn harness(&mut self, thread: &mut dyn Thread, line: &Value) {
		let mut line = line.clone();
		if str_at(&line, "/type") == Some("response") && str_at(&line, "/command") == Some("prompt") {
			match self.prompts.pop_front() {
				Some(id) => line["id"] = json!(id),
				None => return,
			}
		}
		let turned = self.agent.harness(&line.to_string());
		self.turned(thread, turned);
	}

	/// The client wrote `lines`.
	fn client(&mut self, thread: &mut dyn Thread, lines: Vec<String>) {
		for line in lines {
			let turned = self.agent.client(&line);
			self.turned(thread, turned);
		}
	}

	fn turned(&mut self, thread: &mut dyn Thread, turned: Turned) {
		for line in &turned.harness {
			let line: Value = serde_json::from_str(line).unwrap();
			if str_at(&line, "/type") == Some("prompt")
				&& let Some(id) = str_at(&line, "/id")
			{
				self.prompts.push_back(id.to_owned());
			}
		}
		for line in turned.client {
			let Exchanged { signals, lines } = thread.read(&line);
			self.signals.extend(signals);
			self.client(thread, lines);
		}
	}
}
