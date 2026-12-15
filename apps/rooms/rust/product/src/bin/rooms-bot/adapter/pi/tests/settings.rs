//! How the session's settings come from Pi: the model and thinking level
//! it opens with, and each change once Pi confirms it.
use super::*;
use crate::bot::{
	adapter::agent::{Agent, Turned},
	harness::{self, Chosen, Resume, Signal, Stdin, Thread, Turn},
};
use rooms_application::agents::thread::{Set, SetValue};

/// The session opens once Pi has named it, its model, and its thinking
/// levels, in whichever order they arrive. The models stand in a group per
/// provider and are named `provider/id`.
#[test]
fn the_session_opens_with_its_model_and_thinking_level_as_settings() {
	let mut pi = pi(Extensions::None);
	let options = opened(&mut pi);
	assert_eq!(
		options,
		json!([
			{"configId": "model", "name": "Model", "category": "model", "type": "select", "currentValue": "example/fast",
				"options": [{"groupId": "example", "name": "example", "options": [
					{"value": "example/fast", "name": "Fast"}, {"value": "example/deep", "name": "Deep"}]}]},
			{"configId": "thought_level", "name": "Thinking", "category": "thought_level", "type": "select",
				"currentValue": "low", "options": [
					{"value": "off", "name": "off"}, {"value": "low", "name": "low"}, {"value": "high", "name": "high"}]},
		])
	);
	let commands = json!({"commands": [{"name": "review", "description": "Review the change", "source": "extension"}]});
	let listed = read(&mut pi, answered("commands", "get_commands", commands));
	assert_eq!(
		updates(&listed.events),
		[&json!({"sessionUpdate": "available_commands_update",
			"availableCommands": [{"name": "review", "description": "Review the change"}]})]
	);
}

/// Pi with no credential lists no model. With no model chosen, Pi names a
/// placeholder and the session offers no setting. A chosen model stays the
/// session's setting, so a turn reaches Pi and fails for the credential.
#[test]
fn pi_with_no_credential_offers_only_its_chosen_model() {
	let options = |model: Value| {
		let mut pi = pi(Extensions::None);
		let state = json!({"sessionId": SESSION, "model": model, "thinkingLevel": "off"});
		read(&mut pi, answered("state", "get_state", state));
		read(
			&mut pi,
			answered("levels", "get_available_thinking_levels", json!({"levels": ["off"]})),
		);
		let out = read(
			&mut pi,
			answered("models", "get_available_models", json!({"models": []})),
		);
		match &out.events[..] {
			[Event::Opened { options, .. }] => options.clone(),
			events => panic!("{events:?}"),
		}
	};
	assert_eq!(options(json!({"provider": "unknown", "id": "unknown"})), json!([]));
	assert_eq!(
		options(json!({"provider": "example", "id": "fast"})),
		json!([{"configId": "model", "name": "Model", "category": "model", "type": "select",
			"currentValue": "example/fast", "options": [{"groupId": "example", "name": "example",
				"options": [{"value": "example/fast", "name": "fast"}]}]}])
	);
}

#[test]
fn a_command_pi_refuses_before_the_session_opens_fails_the_opening() {
	let mut pi = pi(Extensions::None);
	let refused =
		json!({"id": "state", "type": "response", "command": "get_state", "success": false, "error": "broken"});
	let out = read(&mut pi, refused);
	assert!(matches!(&out.events[..], [Event::NotOpened(refusal)] if refusal.message.contains("broken")));
}

/// A setting changes only once Pi says it did. A new model has thinking
/// levels of its own, so the plug asks for them again.
#[test]
fn a_setting_changes_when_pi_confirms_it() {
	let mut pi = pi(Extensions::None);
	opened(&mut pi);
	let out = pi.set(7, "model", &json!("example/deep")).unwrap();
	assert_eq!(
		serde_json::from_str::<Value>(&out.lines[0]).unwrap(),
		json!({"id": "set-7", "type": "set_model", "provider": "example", "modelId": "deep"})
	);
	assert!(out.events.is_empty());
	let model = json!({"provider": "example", "id": "deep", "name": "Deep"});
	let out = read(&mut pi, answered("set-7", "set_model", model));
	assert!(out.events.is_empty(), "the change settles with the new model's levels");
	assert!(out.lines[0].contains("get_available_thinking_levels"));
	let levels = json!({"levels": ["off", "max"]});
	let out = read(&mut pi, answered("levels", "get_available_thinking_levels", levels));
	let [Event::Settled(7, Ok(options))] = &out.events[..] else {
		panic!("{:?}", out.events);
	};
	assert_eq!(options[0]["currentValue"], "example/deep");
	assert_eq!(options[1]["options"][1]["value"], "max");

	pi.set(8, "thought_level", &json!("max")).unwrap();
	let refused =
		json!({"id": "set-8", "type": "response", "command": "set_thinking_level", "success": false, "error": "no"});
	let out = read(&mut pi, refused);
	assert!(matches!(&out.events[..], [Event::Settled(8, Err(refusal))] if refusal.code == rpc::INVALID_PARAMS));
	assert_eq!(
		pi.options()[1]["currentValue"],
		"low",
		"a refused level leaves the setting as it was"
	);

	for (config, value) in [
		("model", "example/nope"),
		("model", "deep"),
		("thought_level", "high"),
		("colour", "red"),
	] {
		let refused = pi.set(9, config, &json!(value)).unwrap_err();
		assert_eq!(refused.code, rpc::INVALID_PARAMS, "{config}={value}");
	}
}

/// Between Pi's answer to a model change and its list of the new model's
/// levels, a thinking level is not refused as unknown but as not yet listed.
#[test]
fn a_thinking_level_asked_while_a_model_change_settles_is_refused_as_not_yet_listed() {
	let mut pi = pi(Extensions::None);
	opened(&mut pi);
	pi.set(7, "model", &json!("example/deep")).unwrap();
	let model = json!({"provider": "example", "id": "deep", "name": "Deep"});
	read(&mut pi, answered("set-7", "set_model", model));
	let refused = pi.set(8, "thought_level", &json!("max")).unwrap_err();
	assert_eq!(refused.code, rpc::INVALID_REQUEST);
	assert!(refused.message.contains("still listing"), "{}", refused.message);
	let levels = json!({"levels": ["off", "max"]});
	read(&mut pi, answered("levels", "get_available_thinking_levels", levels));
	let out = pi.set(8, "thought_level", &json!("max")).unwrap();
	assert!(out.lines[0].contains("set_thinking_level"), "{:?}", out.lines);
}

/// A model whose thinking levels Pi will not list has none to offer, and the
/// change still settles.
#[test]
fn a_model_change_settles_without_levels_when_pi_refuses_them() {
	let mut pi = pi(Extensions::None);
	opened(&mut pi);
	pi.set(7, "model", &json!("example/deep")).unwrap();
	let model = json!({"provider": "example", "id": "deep", "name": "Deep"});
	read(&mut pi, answered("set-7", "set_model", model));
	let refused = json!({"id": "levels", "type": "response", "command": "get_available_thinking_levels", "success": false, "error": "no"});
	let out = read(&mut pi, refused);
	let [Event::Settled(7, Ok(options))] = &out.events[..] else {
		panic!("{:?}", out.events);
	};
	assert_eq!(options.as_array().unwrap().len(), 1, "the old model's levels are gone");
	let refused = pi.set(8, "thought_level", &json!("high")).unwrap_err();
	assert_eq!(refused.code, rpc::INVALID_PARAMS);
}

/// What the plug sends Pi and the signals the client takes from it, over a
/// thread that runs one turn.
struct Wire {
	agent: Agent<Pi>,
	thread: Box<dyn Thread>,
	sent: Vec<Value>,
	signals: Vec<Signal>,
}

impl Wire {
	/// A turn on Pi resuming `session`, if any, with what members chose in
	/// it, on the operator's `example/fast`, and the session's first lines.
	fn open(session: Option<&str>, chosen: &Chosen) -> Self {
		let turn = Turn {
			prompt: "go on",
			system: "be brief",
			session: session.map(|id| Resume {
				id: id.into(),
				chosen: chosen.clone(),
			}),
			workdir: Path::new("/w"),
			home: Path::new("/w/home"),
			inbox: None,
			state: Path::new("/w/state"),
			model: Some("example/fast"),
			permission: Permission::Full,
			extensions: Extensions::None,
			check_in: false,
		};
		let adapter = harness::lookup("pi", Path::new("/glowcap")).unwrap();
		let Stdin::Thread { prompt, thread } = adapter.invocation(&turn).stdin else {
			panic!("a turn holds a thread");
		};
		let mut wire = Self {
			agent: Agent::new("pi", pi(Extensions::None)),
			thread,
			sent: Vec::new(),
			signals: Vec::new(),
		};
		let opening = wire.thread.open("m1", &prompt);
		wire.client(opening);
		wire
	}

	/// Answer the plug's opening reads: Pi runs `example/fast` at `level`
	/// of `levels`.
	fn opened(&mut self, level: &str, levels: &[&str]) {
		let state = json!({"sessionId": SESSION, "model": fast(), "thinkingLevel": level});
		self.pi(answered("state", "get_state", state));
		self.pi(answered(
			"models",
			"get_available_models",
			json!({"models": [fast(), deep()]}),
		));
		self.pi(answered(
			"levels",
			"get_available_thinking_levels",
			json!({"levels": levels}),
		));
	}

	/// A member's change, carried to Pi.
	fn set(&mut self, id: &str, value: &str) {
		let set = Set {
			id: id.into(),
			value: SetValue::Choice(value.into()),
		};
		let (_, line) = self.thread.set(&set).expect("an open session takes a change");
		self.client(vec![line]);
	}

	fn client(&mut self, lines: Vec<String>) {
		for line in lines {
			let turned = self.agent.client(&line);
			self.turned(turned);
		}
	}

	fn pi(&mut self, line: Value) {
		let turned = self.agent.harness(&line.to_string());
		self.turned(turned);
	}

	fn turned(&mut self, turned: Turned) {
		let harness = turned.harness.iter().map(|line| serde_json::from_str(line).unwrap());
		self.sent.extend(harness);
		for line in turned.client {
			let read = self.thread.read(&line);
			self.signals.extend(read.signals);
			self.client(read.lines);
		}
	}

	fn last(&self) -> &Value {
		self.sent.last().unwrap()
	}

	/// The id of the last request the plug sent Pi, which must be `kind`.
	fn asked(&self, kind: &str) -> String {
		assert_eq!(self.last()["type"], kind, "{:?}", self.sent);
		self.last()["id"].as_str().unwrap().to_owned()
	}
}

fn fast() -> Value {
	json!({"provider": "example", "id": "fast", "name": "Fast"})
}

fn deep() -> Value {
	json!({"provider": "example", "id": "deep", "name": "Deep"})
}

fn chosen(sets: &[(&str, &str)]) -> Chosen {
	let mut chosen = Chosen::default();
	for (id, value) in sets {
		chosen.chose(Set {
			id: (*id).into(),
			value: SetValue::Choice((*value).into()),
		});
	}
	chosen
}

/// A resumed session takes back the model and thinking level a member chose
/// in it. The level waits for the model's change to settle, because Pi lists
/// the deeper model's levels only once it runs that model.
#[test]
fn a_resumed_session_takes_back_a_chosen_model_and_thinking_level() {
	let chosen = chosen(&[("model", "example/deep"), ("thought_level", "max")]);
	let mut wire = Wire::open(Some(SESSION), &chosen);
	wire.opened("low", &["off", "low", "high"]);
	let id = wire.asked("set_model");
	assert_eq!(
		wire.last()["modelId"],
		"deep",
		"the operator's model is current, so the member's goes first"
	);
	wire.pi(answered(&id, "set_model", deep()));
	wire.asked("get_available_thinking_levels");
	wire.pi(answered(
		"levels",
		"get_available_thinking_levels",
		json!({"levels": ["off", "max"]}),
	));
	let id = wire.asked("set_thinking_level");
	assert_eq!(wire.last()["level"], "max");
	wire.pi(answered(&id, "set_thinking_level", Value::Null));
	assert_eq!(wire.last()["type"], "prompt", "{:?}", wire.sent);
}

/// A member's thinking level that Pi lowers when a member picks a model
/// whose levels stop below it no longer stands: the session keeps only the
/// model, and the next start sets only the model and says nothing of the
/// level. Pi says the lowered level before it answers the model's change.
#[test]
fn a_level_pi_lowers_for_a_chosen_model_is_not_taken_back() {
	let mut wire = Wire::open(None, &Chosen::default());
	wire.opened("low", &["off", "low", "high"]);
	assert_eq!(wire.last()["type"], "prompt", "{:?}", wire.sent);
	wire.set("thought_level", "high");
	let id = wire.asked("set_thinking_level");
	wire.pi(answered(&id, "set_thinking_level", Value::Null));
	wire.set("model", "example/deep");
	let id = wire.asked("set_model");
	wire.pi(json!({"type": "thinking_level_changed", "level": "low"}));
	wire.pi(answered(&id, "set_model", deep()));
	wire.asked("get_available_thinking_levels");
	wire.pi(answered(
		"levels",
		"get_available_thinking_levels",
		json!({"levels": ["off", "low"]}),
	));
	let only_model = chosen(&[("model", "example/deep")]);
	let standing = wire.signals.iter().rev().find_map(|signal| match signal {
		Signal::Chosen { session, chosen } => Some((session.as_str(), chosen)),
		_ => None,
	});
	assert_eq!(standing, Some((SESSION, &only_model)), "{:?}", wire.signals);

	let mut wire = Wire::open(Some(SESSION), &only_model);
	wire.opened("low", &["off", "low", "high"]);
	let id = wire.asked("set_model");
	wire.pi(answered(&id, "set_model", deep()));
	wire.asked("get_available_thinking_levels");
	wire.pi(answered(
		"levels",
		"get_available_thinking_levels",
		json!({"levels": ["off", "low"]}),
	));
	assert_eq!(
		wire.last()["type"],
		"prompt",
		"only the model is set back: {:?}",
		wire.sent
	);
	assert!(
		!wire
			.signals
			.iter()
			.any(|signal| matches!(signal, Signal::Step(_) | Signal::Chosen { .. })),
		"{:?}",
		wire.signals
	);
}
