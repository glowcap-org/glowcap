//! What a session reports of its thread, and how a reader's setting goes to
//! the adapter and comes back.
use super::*;
use crate::harness::{
	Thread,
	acp::run::testing::{Run, SESSION, setup},
};

/// A model choice in groups and a toggle.
fn options(model: &str) -> Value {
	thinking(model, false)
}

/// The options a session lists with `model` and thinking `think`.
fn thinking(model: &str, think: bool) -> Value {
	json!([
		{"configId": "model", "name": "Model", "type": "select", "currentValue": model, "options": [
			{"group": "fast", "name": "Fast", "options": [{"value": "haiku", "name": "Haiku"}]},
			{"group": "deep", "name": "Deep", "options": [{"value": "opus", "name": "Opus"}]},
		]},
		{"configId": "think", "name": "Thinking", "type": "boolean", "currentValue": think},
		{"configId": "odd", "name": "Odd", "type": "slider", "currentValue": 3},
		{"name": "No id", "type": "boolean", "currentValue": true},
	])
}

fn settings(model: &str) -> Change {
	thought(model, false)
}

/// The settings a session shows with `model` and thinking `think`.
fn thought(model: &str, think: bool) -> Change {
	let choice = |value: &str, name: &str, group: &str| Choice {
		value: value.into(),
		name: name.into(),
		group: Some(group.into()),
	};
	Change::Settings(vec![
		Setting {
			id: "model".into(),
			name: "Model".into(),
			value: SettingValue::Choice {
				current: model.into(),
				choices: vec![choice("haiku", "Haiku", "Fast"), choice("opus", "Opus", "Deep")],
			},
		},
		Setting {
			id: "think".into(),
			name: "Thinking".into(),
			value: SettingValue::Toggle(think),
		},
	])
}

#[test]
fn a_session_reports_settings_commands_and_context_and_skips_what_it_cannot_read() {
	let mut usage_state = super::Usage::default();
	let update = json!({"update": {"sessionUpdate": "config_option_update", "configOptions": options("opus")}});
	assert_eq!(super::update(&update, &mut usage_state), Some(settings("opus")));
	let commands = json!({"update": {"sessionUpdate": "available_commands_update", "availableCommands": [
		{"name": "review", "description": "Review the diff", "input": {"hint": "path"}},
		{"type": "command", "name": "plan", "description": "Plan first"},
		{"type": "skill", "name": "later", "description": "A kind this bot does not know"},
		{"name": "bare"},
	]}});
	let offered = |name: &str, description: &str, hint: Option<&str>| Command {
		name: name.into(),
		description: description.into(),
		hint: hint.map(str::to_owned),
	};
	assert_eq!(
		super::update(&commands, &mut usage_state),
		Some(Change::Commands(vec![
			offered("review", "Review the diff", Some("path")),
			offered("plan", "Plan first", None),
		]))
	);
	let usage = json!({"update": {"sessionUpdate": "usage_update", "used": 1200, "size": 200_000,
		"cost": {"amount": 0.1, "currency": "USD"}}});
	assert_eq!(
		super::update(&usage, &mut usage_state),
		Some(Change::Context(Some(Context {
			used: 1200,
			size: 200_000
		})))
	);
	for turn in ["agent_message_chunk", "session_info_update", "current_mode_update"] {
		assert_eq!(
			super::update(&json!({"update": {"sessionUpdate": turn}}), &mut usage_state),
			None
		);
	}
	let partial = json!({"update": {"sessionUpdate": "usage_update", "used": 1}});
	assert_eq!(
		super::update(&partial, &mut usage_state),
		Some(Change::Context(Some(Context { used: 1, size: 200_000 })))
	);
}

#[test]
fn usage_omission_keeps_a_counter_and_null_clears_it() {
	let mut usage = super::Usage::default();
	let mut patch = |value: Value| usage.patch(&value);
	let both = |used, size| Some(Change::Context(Some(Context { used, size })));
	assert_eq!(patch(json!({"used": 0})), Some(Change::Context(None)));
	assert_eq!(patch(json!({"size": 100})), both(0, 100));
	assert_eq!(patch(json!({"cost": null})), None);
	assert_eq!(patch(json!({"used": 7, "size": "bad"})), None);
	assert_eq!(patch(json!({"used": u64::MAX})), None);
	assert_eq!(patch(json!({"size": 120})), both(0, 120));
	assert_eq!(patch(json!({"size": null})), Some(Change::Context(None)));
	assert_eq!(patch(json!({"used": 12})), Some(Change::Context(None)));
	assert_eq!(patch(json!({"size": 150})), both(12, 150));
	assert_eq!(patch(json!({"used": null})), Some(Change::Context(None)));
}

/// What a member chose in the session, in the order of `sets`.
fn chosen(sets: &[&Set]) -> Signal {
	let mut chosen = crate::harness::Chosen::default();
	for set in sets {
		chosen.chose((*set).clone());
	}
	Signal::Chosen {
		session: SESSION.into(),
		chosen,
	}
}

/// Open a run whose session reports its settings, and check the report.
fn opened(initialized: Value) -> Run {
	let (mut run, _) = Run::open(setup());
	run.respond(0, initialized);
	let (signals, _) = run.respond(1, json!({"sessionId": SESSION, "configOptions": options("opus")}));
	assert!(signals.contains(&Signal::Thread(settings("opus"))), "{signals:?}");
	run
}

/// A reader's change goes out tagged with its kind, a changed setting comes
/// back whole and is remembered before its answer, a refusal answers in the
/// adapter's words, and no more than [`MAX_CHANGING`] wait. A change the
/// adapter makes after nobody waits for it is still remembered.
#[test]
fn a_session_reports_its_settings_and_takes_a_change() {
	let initialized = json!({"protocolVersion": 2, "info": {"name": "agent", "version": "1"},
		"capabilities": {"session": {"systemPrompt": {}}}});
	let mut run = opened(initialized);
	let haiku = Set {
		id: "model".into(),
		value: SetValue::Choice("haiku".into()),
	};
	let (request, line) = run.client.set(&haiku).expect("an open session takes a change");
	let asked: Value = serde_json::from_str(&line).unwrap();
	assert_eq!(asked["method"], "session/set_config_option");
	assert_eq!(
		asked["params"],
		json!({"sessionId": SESSION, "configId": "model", "value": "haiku", "type": "id"})
	);
	assert_eq!(asked["id"].as_u64(), Some(request));
	let (signals, _) = run.respond(request, json!({"configOptions": options("haiku")}));
	let made = Signal::SetAnswer {
		request,
		outcome: Ok(()),
	};
	assert_eq!(signals, [Signal::Thread(settings("haiku")), chosen(&[&haiku]), made]);

	let think = Set {
		id: "think".into(),
		value: SetValue::Toggle(true),
	};
	let (request, line) = run.client.set(&think).expect("an open session takes a change");
	let asked: Value = serde_json::from_str(&line).unwrap();
	assert_eq!(asked["params"]["type"], "boolean");
	assert_eq!(asked["params"]["value"], true);
	let (signals, _) = run.refuse(request, -32602, "no such value");
	let refused = Signal::SetAnswer {
		request,
		outcome: Err("no such value".into()),
	};
	assert_eq!(signals, [refused]);

	let waiting: Vec<_> = (0..=MAX_CHANGING).map(|_| run.client.set(&think)).collect();
	assert!(waiting[..MAX_CHANGING].iter().all(Option::is_some));
	assert_eq!(waiting[MAX_CHANGING], None);

	let first = waiting[0].as_ref().map(|(request, _)| *request).unwrap();
	let withdrawn: Value = serde_json::from_str(&run.client.withdraw_set(first).unwrap()).unwrap();
	assert_eq!(withdrawn["method"], "$/cancel_request");
	assert_eq!(withdrawn["params"], json!({"requestId": first}));
	assert_eq!(run.client.withdraw_set(first), None, "a change is withdrawn once");
	assert!(
		run.client.set(&think).is_some(),
		"a change nobody waits for no longer holds a place"
	);
	let (signals, _) = run.respond(first, json!({"configOptions": thinking("haiku", true)}));
	assert_eq!(
		signals,
		[Signal::Thread(thought("haiku", true)), chosen(&[&haiku, &think])],
		"a late answer still shows and remembers what the adapter made, and settles no one"
	);
}

/// A change the adapter accepts after the session began closing is still
/// remembered for the session it was asked of.
#[test]
fn a_change_accepted_while_the_session_closes_is_remembered() {
	let initialized = json!({"protocolVersion": 2, "info": {"name": "agent", "version": "1"},
		"capabilities": {"session": {"systemPrompt": {}}}});
	let mut run = opened(initialized);
	let haiku = Set {
		id: "model".into(),
		value: SetValue::Choice("haiku".into()),
	};
	let (request, _) = run.client.set(&haiku).expect("an open session takes a change");
	assert!(!run.client.close().is_empty(), "the session closes");
	let (signals, _) = run.respond(request, json!({"configOptions": options("haiku")}));
	assert!(signals.contains(&chosen(&[&haiku])), "{signals:?}");
}

/// The client remembers no more than [`MAX_CHANGING`] withdrawn changes, and
/// the answer to one it forgot is an answer to nothing the run waits on.
#[test]
fn a_late_answer_to_a_forgotten_setting_change_is_ignored() {
	let initialized = json!({"protocolVersion": 2, "info": {"name": "agent", "version": "1"},
		"capabilities": {"session": {"systemPrompt": {}}}});
	let mut run = opened(initialized);
	let think = Set {
		id: "think".into(),
		value: SetValue::Toggle(true),
	};
	let lapsed: Vec<u64> = (0..=MAX_CHANGING)
		.map(|_| {
			let (request, _) = run.client.set(&think).expect("a withdrawn change holds no place");
			assert!(run.client.withdraw_set(request).is_some());
			request
		})
		.collect();
	let (signals, lines) = run.respond(lapsed[0], json!({"configOptions": options("haiku")}));
	assert_eq!((signals, lines), (Vec::new(), Vec::new()));
	let (signals, _) = run.respond(lapsed[1], json!({"configOptions": thinking("haiku", true)}));
	assert_eq!(
		signals,
		[Signal::Thread(thought("haiku", true)), chosen(&[&think])],
		"the change after the forgotten one is still remembered"
	);
	let (request, _) = run.client.set(&think).expect("the session still takes a change");
	let (signals, _) = run.respond(request, json!({"configOptions": thinking("opus", true)}));
	let made = Signal::SetAnswer {
		request,
		outcome: Ok(()),
	};
	assert_eq!(
		signals,
		[Signal::Thread(thought("opus", true)), made],
		"a choice already remembered is not reported again"
	);
}

#[test]
fn a_session_that_is_not_open_takes_no_change() {
	let (mut run, _) = Run::open(setup());
	let set = Set {
		id: "model".into(),
		value: SetValue::Choice("haiku".into()),
	};
	assert_eq!(run.client.set(&set), None);
}
