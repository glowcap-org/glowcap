//! How the session's settings come from Pi: the model and thinking level
//! it opens with, and each change once Pi confirms it.
use super::*;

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
