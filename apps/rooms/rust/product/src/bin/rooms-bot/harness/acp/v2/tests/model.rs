//! How a run puts its session on the model the operator chose: through the
//! session's one model setting, or not at all.
use super::*;

/// A run of `model` whose session opened with `options`, with what opening
/// it signalled and wrote.
fn opened(model: &str, options: Value) -> (Run, Vec<Signal>, Vec<Value>) {
	let (mut run, _) = Run::open(Setup {
		model: Some(model.into()),
		..setup()
	});
	run.respond(0, initialized(false));
	let (signals, lines) = run.respond(1, json!({"sessionId": SESSION, "configOptions": options}));
	(run, signals, lines)
}

fn setting() -> Value {
	json!({"configId": "model", "name": "Model", "category": "model", "type": "select", "currentValue": "sonnet",
		"options": [{"group": "g", "name": "G", "options": [{"value": "sonnet", "name": "Sonnet"}, {"value": "opus", "name": "Opus"}]}]})
}

#[test]
fn a_model_is_chosen_by_the_sessions_model_setting() {
	let mode = json!({"configId": "mode", "name": "Mode", "category": "mode", "type": "select", "currentValue": "a",
		"options": []});
	let (mut run, _, lines) = opened("opus", json!([mode, setting()]));
	assert_eq!(lines[0]["method"], "session/set_config_option");
	assert_eq!(
		lines[0]["params"],
		json!({"sessionId": SESSION, "configId": "model", "type": "id", "value": "opus"})
	);
	let (_, lines) = run.respond(2, json!({"configOptions": []}));
	assert_eq!(lines[0]["method"], "session/prompt");

	let (_, _, lines) = opened("sonnet", json!([setting()]));
	assert_eq!(
		lines[0]["method"], "session/prompt",
		"a session already on the model is prompted at once"
	);
}

#[test]
fn a_model_the_session_cannot_run_is_refused_before_the_prompt() {
	let (run, signals, lines) = opened("huge", json!([setting()]));
	assert!(
		matches!(signals[1], Signal::Thread(_)),
		"the session's settings are reported before the run is refused: {signals:?}"
	);
	assert_eq!(
		signals[2..],
		[
			Signal::Thread(Change::Commands(Vec::new())),
			Signal::Failure(FailureKind::Declined, "the adapter offers no model named huge".into())
		]
	);
	assert_eq!(lines, Vec::<Value>::new());
	assert!(run.client.settled());

	let mut nameless = setting();
	nameless.as_object_mut().map(|setting| setting.remove("configId"));
	let (_, signals, lines) = opened("opus", json!([nameless]));
	assert_eq!(
		signals,
		[
			Signal::Session(SESSION.into()),
			Signal::Thread(Change::Settings(Vec::new())),
			Signal::Thread(Change::Commands(Vec::new())),
			Signal::Failure(FailureKind::Declined, "the adapter's model setting has no id".into())
		],
		"a setting the bot cannot name never leaves the run on another model"
	);
	assert_eq!(lines, Vec::<Value>::new());

	for (code, kind) in [
		(rpc::AUTH_REQUIRED, FailureKind::SignIn),
		(-32602, FailureKind::Declined),
	] {
		let (mut run, _, _) = opened("opus", json!([setting()]));
		let (signals, _) = run.refuse(2, code, "no");
		assert_eq!(signals, [Signal::Failure(kind, "no".into())], "{code}");
	}
}

#[test]
fn effort_follows_the_selected_models_menu_and_uses_the_adapters_id() {
	let (mut run, _) = Run::open(Setup {
		model: Some("opus".into()),
		effort: Some("high".into()),
		..setup()
	});
	run.respond(0, initialized(false));
	let (_, lines) = run.respond(1, json!({"sessionId":SESSION,"configOptions":[setting()]}));
	assert_eq!(lines[0]["params"]["configId"], "model");
	let effort = json!({"configId":"thinking","category":"thought_level","type":"select","name":"Thinking","currentValue":"low","options":[{"value":"high","name":"High"}]});
	let (_, lines) = run.respond(2, json!({"configOptions":[effort]}));
	assert_eq!(
		lines[0]["params"],
		json!({"sessionId":SESSION,"configId":"thinking","type":"id","value":"high"})
	);
	let (_, lines) = run.respond(3, json!({}));
	assert_eq!(lines[0]["method"], "session/prompt");
}

#[test]
fn unavailable_effort_does_not_fall_through_to_a_prompt() {
	let (mut run, _) = Run::open(Setup {
		effort: Some("high".into()),
		..setup()
	});
	run.respond(0, initialized(false));
	let (signals, lines) = run.respond(1, json!({"sessionId":SESSION,"configOptions":[setting()]}));
	assert!(lines.is_empty());
	assert!(matches!(signals.last(),Some(Signal::Failure(FailureKind::Declined,detail)) if detail.contains("effort")));
}

#[test]
fn ambiguous_selection_cannot_change_an_unrelated_option() {
	let (_, signals, lines) = opened(
		"opus",
		json!([setting(),{"configId":"model","category":"mode","type":"select"}]),
	);
	assert!(lines.is_empty());
	assert!(matches!(signals.last(),Some(Signal::Failure(FailureKind::Declined,detail)) if detail.contains("reused")));
}
