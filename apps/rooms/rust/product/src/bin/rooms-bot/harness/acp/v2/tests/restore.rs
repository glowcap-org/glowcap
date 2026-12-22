//! How a resumed session takes back the settings a member chose in it: after
//! the operator's model, before the prompt, one at a time and in order.
use super::*;
use crate::bot::harness::{Chosen, Resume, acp::run::testing::parsed};
use rooms_application::agents::thread::{Set, SetValue};

fn choice(id: &str, value: &str) -> Set {
	Set {
		id: id.into(),
		value: SetValue::Choice(value.into()),
	}
}

fn toggle(id: &str, on: bool) -> Set {
	Set {
		id: id.into(),
		value: SetValue::Toggle(on),
	}
}

fn chosen(sets: &[Set]) -> Chosen {
	let mut chosen = Chosen::default();
	for set in sets {
		chosen.chose(set.clone());
	}
	chosen
}

/// The session's settings, with `model` and `effort` current and thinking
/// `think`.
fn options(model: &str, effort: &str, think: bool) -> Value {
	json!([
		{"configId": "model", "name": "Model", "category": "model", "type": "select", "currentValue": model,
			"options": [{"group": "g", "name": "G", "options": [
				{"value": "sonnet", "name": "Sonnet"}, {"value": "opus", "name": "Opus"}]}]},
		{"configId": "effort", "name": "Effort", "type": "select", "currentValue": effort,
			"options": [{"value": "low", "name": "Low"}, {"value": "high", "name": "High"}]},
		{"configId": "think", "name": "Thinking", "type": "boolean", "currentValue": think},
	])
}

/// A run that resumes the session [`OLD`] remembering `remembered`, on the
/// operator's `model`, with what resuming it on `opened` signalled and wrote.
fn resumed(model: Option<&str>, remembered: &[Set], opened: Value) -> (Run, Vec<Signal>, Vec<Value>) {
	let (mut run, _) = Run::open(Setup {
		model: model.map(Into::into),
		resume: Some(Resume {
			id: OLD.into(),
			chosen: chosen(remembered),
		}),
		..setup()
	});
	run.respond(0, initialized(false));
	let (signals, lines) = run.respond(1, json!({"configOptions": opened}));
	(run, signals, lines)
}

fn set_line(id: &str, value: Value) -> Value {
	let kind = if value.is_boolean() { "boolean" } else { "id" };
	json!({"sessionId": OLD, "configId": id, "type": kind, "value": value})
}

fn unrestored(setting: &str, value: &str) -> Signal {
	Signal::Step(Step::of(Act::Unrestored {
		setting: setting.into(),
		value: value.into(),
	}))
}

fn remembered(sets: &[Set]) -> Signal {
	Signal::Chosen {
		session: OLD.into(),
		chosen: chosen(sets),
	}
}

/// The operator's model goes first, then each remembered choice waits for
/// the answer to the one before it, oldest first, and only then the prompt.
#[test]
fn remembered_choices_follow_the_operators_model_one_at_a_time_before_the_prompt() {
	let (mut run, _, lines) = resumed(
		Some("opus"),
		&[toggle("think", true), choice("effort", "high")],
		options("sonnet", "low", false),
	);
	assert_eq!(lines.len(), 1, "one change at a time: {lines:?}");
	assert_eq!(lines[0]["params"], set_line("model", json!("opus")));
	let (_, lines) = run.respond(2, json!({"configOptions": options("opus", "low", false)}));
	assert_eq!(lines.len(), 1, "{lines:?}");
	assert_eq!(lines[0]["params"], set_line("think", json!(true)));
	let (_, lines) = run.respond(3, json!({"configOptions": options("opus", "low", true)}));
	assert_eq!(lines.len(), 1, "{lines:?}");
	assert_eq!(lines[0]["params"], set_line("effort", json!("high")));
	let (signals, lines) = run.respond(4, json!({"configOptions": options("opus", "high", true)}));
	assert_eq!(lines[0]["method"], "session/prompt");
	assert!(
		!signals.iter().any(|signal| matches!(signal, Signal::Chosen { .. })),
		"taking a choice back changes nothing remembered: {signals:?}"
	);
}

/// A value the session already holds sends nothing, and with no operator
/// model the first remembered choice goes at once.
#[test]
fn a_remembered_value_the_session_already_holds_sends_nothing() {
	let (_, _, lines) = resumed(
		Some("opus"),
		&[choice("model", "opus"), choice("effort", "high")],
		options("opus", "high", false),
	);
	assert_eq!(lines[0]["method"], "session/prompt", "{lines:?}");

	let (_, _, lines) = resumed(None, &[choice("effort", "high")], options("sonnet", "low", false));
	assert_eq!(lines[0]["params"], set_line("effort", json!("high")));
}

/// A member's model choice replaces the operator's for the session it was
/// made in.
#[test]
fn a_remembered_model_replaces_the_operators() {
	let (mut run, _, lines) = resumed(
		Some("sonnet"),
		&[choice("model", "opus")],
		options("opus", "low", false),
	);
	assert_eq!(lines[0]["params"], set_line("model", json!("sonnet")));
	let (_, lines) = run.respond(2, json!({"configOptions": options("sonnet", "low", false)}));
	assert_eq!(lines[0]["params"], set_line("model", json!("opus")));
}

fn told(signals: &[Signal]) -> bool {
	signals
		.iter()
		.any(|signal| matches!(signal, Signal::Step(_) | Signal::Chosen { .. }))
}

/// A value the session no longer offers is skipped without asking. The turn
/// the accepted prompt starts says so in the session's words, and only then
/// is the value forgotten.
#[test]
fn a_value_no_longer_offered_is_forgotten_and_the_next_turn_says_so() {
	let remembered_sets = [choice("effort", "max"), choice("gone", "x"), toggle("think", true)];
	let (mut run, signals, lines) = resumed(None, &remembered_sets, options("sonnet", "low", false));
	assert_eq!(lines[0]["params"], set_line("think", json!(true)), "{lines:?}");
	assert!(
		!told(&signals),
		"nothing is told or forgotten before a turn: {signals:?}"
	);
	let (signals, lines) = run.respond(2, json!({"configOptions": options("sonnet", "low", true)}));
	assert!(!told(&signals), "{signals:?}");
	assert_eq!(lines[0]["method"], "session/prompt");
	let request = lines[0]["id"].as_u64().unwrap();
	let (signals, _) = run.respond(request, json!({"messageId": "u1"}));
	assert_eq!(
		signals,
		[
			unrestored("Effort", "max"),
			unrestored("gone", "x"),
			remembered(&[toggle("think", true)])
		],
		"the turn hears each in the names the session uses, or the id it was given"
	);
}

/// A refused remembered value is skipped and the run goes on, where a
/// refused operator model ends it. The turn says so and it is forgotten.
#[test]
fn a_refused_remembered_value_is_forgotten_and_the_run_goes_on() {
	let (mut run, _, lines) = resumed(None, &[toggle("think", true)], options("sonnet", "low", false));
	assert_eq!(lines[0]["params"], set_line("think", json!(true)));
	let (signals, lines) = run.refuse(2, -32602, "no");
	assert_eq!(signals, []);
	assert_eq!(lines[0]["method"], "session/prompt");
	let request = lines[0]["id"].as_u64().unwrap();
	let (signals, _) = run.respond(request, json!({"messageId": "u1"}));
	assert_eq!(signals, [unrestored("Thinking", "on"), remembered(&[])]);
}

/// A session that closes before the adapter takes a prompt tells nothing and
/// forgets nothing, so the next start tries the value again.
#[test]
fn a_close_before_any_prompt_keeps_what_could_not_be_taken_back() {
	let (mut run, signals, lines) = resumed(None, &[choice("effort", "max")], options("sonnet", "low", false));
	assert_eq!(lines[0]["method"], "session/prompt");
	let request = lines[0]["id"].as_u64().unwrap();
	let close = run.client.close();
	let close = parsed(close.last().expect("the session closes"));
	let (closed, _) = run.respond(close["id"].as_u64().unwrap(), json!({}));
	let (answered, _) = run.respond(request, json!({"messageId": "u1"}));
	for signals in [signals, closed, answered] {
		assert!(!told(&signals), "{signals:?}");
	}
}

/// A member who changes a setting the session could not take back, before
/// any turn tells of it, replaces it, and the turn says nothing of it.
#[test]
fn a_members_later_choice_replaces_an_untold_one() {
	let (mut run, _, lines) = resumed(None, &[choice("effort", "max")], options("sonnet", "low", false));
	assert_eq!(lines[0]["method"], "session/prompt");
	let prompt = lines[0]["id"].as_u64().unwrap();
	let high = choice("effort", "high");
	let (request, _) = run.client.set(&high).expect("an open session takes a change");
	let (signals, _) = run.respond(request, json!({"configOptions": options("sonnet", "high", false)}));
	assert!(signals.contains(&remembered(&[high])), "{signals:?}");
	let (signals, _) = run.respond(prompt, json!({"messageId": "u1"}));
	assert!(!told(&signals), "the member's choice stands: {signals:?}");
}

/// A remembered choice the agent sets otherwise along with a member's change
/// no longer stands, and an answer that lists no settings keeps it.
#[test]
fn a_choice_the_agent_sets_otherwise_no_longer_stands() {
	let think = toggle("think", true);
	let (mut run, _, lines) = resumed(None, std::slice::from_ref(&think), options("sonnet", "low", true));
	assert_eq!(lines[0]["method"], "session/prompt");
	let opus = choice("model", "opus");
	let (request, _) = run.client.set(&opus).expect("an open session takes a change");
	let (signals, _) = run.respond(request, json!({}));
	assert!(signals.contains(&remembered(&[think, opus.clone()])), "{signals:?}");
	let sonnet = choice("model", "sonnet");
	let (request, _) = run.client.set(&sonnet).expect("an open session takes a change");
	let (signals, _) = run.respond(request, json!({"configOptions": options("sonnet", "low", false)}));
	assert!(signals.contains(&remembered(&[sonnet])), "{signals:?}");
	let effort = choice("effort", "high");
	let (request, _) = run.client.set(&effort).expect("an open session takes a change");
	let only_model = json!([options("sonnet", "low", false)[0]]);
	let (signals, _) = run.respond(request, json!({"configOptions": only_model}));
	assert!(
		signals.contains(&remembered(&[choice("model", "sonnet"), effort])),
		"the member's own accepted choice stands, held or not before: {signals:?}"
	);
}

/// A member's change of another setting while a remembered choice waits to
/// be taken back leaves that choice stored, and it is then taken back.
#[test]
fn a_members_change_of_another_setting_leaves_a_waiting_choice() {
	let think = toggle("think", true);
	let high = choice("effort", "high");
	let (mut run, _, lines) = resumed(None, &[think.clone(), high.clone()], options("sonnet", "low", false));
	assert_eq!(lines[0]["params"], set_line("think", json!(true)));
	let opus = choice("model", "opus");
	let (request, _) = run.client.set(&opus).expect("an opening session takes a change");
	let (signals, _) = run.respond(request, json!({"configOptions": options("opus", "low", false)}));
	assert!(signals.contains(&remembered(&[think, high, opus])), "{signals:?}");
	let (_, lines) = run.respond(2, json!({"configOptions": options("opus", "low", true)}));
	assert_eq!(lines[0]["params"], set_line("effort", json!("high")), "{lines:?}");
}

/// A member's change of another setting after a remembered value could not
/// be set back leaves the line for the first accepted prompt, which forgets
/// the value then.
#[test]
fn a_members_change_of_another_setting_leaves_the_line_to_tell() {
	let max = choice("effort", "max");
	let (mut run, _, lines) = resumed(None, std::slice::from_ref(&max), options("sonnet", "low", false));
	assert_eq!(lines[0]["method"], "session/prompt");
	let prompt = lines[0]["id"].as_u64().unwrap();
	let opus = choice("model", "opus");
	let (request, _) = run.client.set(&opus).expect("an open session takes a change");
	let (signals, _) = run.respond(request, json!({"configOptions": options("opus", "low", false)}));
	assert!(signals.contains(&remembered(&[max, opus.clone()])), "{signals:?}");
	let (signals, _) = run.respond(prompt, json!({"messageId": "u1"}));
	assert_eq!(signals, [unrestored("Effort", "max"), remembered(&[opus])]);
}

/// A member's refused change of a setting whose remembered choice waits
/// leaves the session on the value it opened with and the choice stored, so
/// the next start takes it back.
#[test]
fn a_members_refused_change_leaves_the_waiting_choice_for_the_next_start() {
	let think = toggle("think", true);
	let (mut run, _, lines) = resumed(
		None,
		&[think.clone(), choice("effort", "high")],
		options("sonnet", "low", false),
	);
	assert_eq!(lines[0]["params"], set_line("think", json!(true)));
	let (request, _) = run
		.client
		.set(&choice("effort", "low"))
		.expect("an opening session takes a change");
	let (signals, _) = run.refuse(request, -32602, "no");
	assert!(!told(&signals), "{signals:?}");
	let (signals, lines) = run.respond(2, json!({"configOptions": options("sonnet", "low", true)}));
	assert_eq!(lines[0]["method"], "session/prompt", "{lines:?}");
	assert!(!told(&signals), "the stored choices are unchanged: {signals:?}");
}

/// A setting the agent lists only once the model change settles is taken
/// back from that later list.
#[test]
fn a_setting_listed_after_the_model_settles_is_taken_back() {
	let only_model = json!([options("sonnet", "low", false)[0]]);
	let (mut run, _, lines) = resumed(Some("opus"), &[choice("effort", "high")], only_model);
	assert_eq!(lines[0]["params"], set_line("model", json!("opus")));
	let (_, lines) = run.respond(2, json!({"configOptions": options("opus", "low", false)}));
	assert_eq!(lines[0]["params"], set_line("effort", json!("high")));
}

/// A member who changes a setting while the session opens wins over the
/// remembered choice of the same setting, and that change is remembered.
#[test]
fn a_members_change_while_restoring_wins() {
	let (mut run, _, lines) = resumed(
		None,
		&[toggle("think", true), choice("effort", "high")],
		options("sonnet", "low", false),
	);
	assert_eq!(lines[0]["params"], set_line("think", json!(true)));
	let low = choice("effort", "low");
	let (request, line) = run.client.set(&low).expect("an opening session takes a change");
	assert_eq!(parsed(&line)["params"], set_line("effort", json!("low")));
	let (_, lines) = run.respond(2, json!({"configOptions": options("sonnet", "low", true)}));
	assert_eq!(
		lines[0]["method"], "session/prompt",
		"the remembered effort is not sent over the member's: {lines:?}"
	);
	let (signals, _) = run.respond(request, json!({"configOptions": options("sonnet", "low", true)}));
	assert!(
		signals.contains(&remembered(&[toggle("think", true), low])),
		"{signals:?}"
	);
}

/// A `config_option_update` that shows a held setting at another value, as
/// when the agent changes it itself, ends that choice, so no later start sets
/// it back. An update that leaves every choice standing tells nothing.
#[test]
fn an_update_that_changes_a_held_setting_ends_the_choice() {
	let think = toggle("think", true);
	let (mut run, _, lines) = resumed(
		None,
		&[think.clone(), choice("effort", "high")],
		options("sonnet", "high", true),
	);
	assert_eq!(lines[0]["method"], "session/prompt", "both are held: {lines:?}");
	let lowered = json!({"sessionUpdate": "config_option_update", "configOptions": options("sonnet", "low", true)});
	let (signals, _) = run.update(lowered.clone());
	assert!(signals.contains(&remembered(&[think])), "{signals:?}");
	let (signals, _) = run.update(lowered);
	assert!(!told(&signals), "{signals:?}");
}

/// An update that comes while a change is in flight names the settings the
/// next choice is judged by, so a value the session took in the meantime is
/// not sent.
#[test]
fn an_update_while_restoring_names_the_settings_the_next_choice_is_judged_by() {
	let (mut run, _, lines) = resumed(
		None,
		&[choice("model", "opus"), choice("effort", "high")],
		options("sonnet", "low", false),
	);
	assert_eq!(lines[0]["params"], set_line("model", json!("opus")));
	run.update(json!({"sessionUpdate": "config_option_update", "configOptions": options("opus", "high", false)}));
	let (_, lines) = run.respond(2, json!({}));
	assert_eq!(
		lines[0]["method"], "session/prompt",
		"effort is already high: {lines:?}"
	);
}

/// The answer to a remembered change that shows an earlier restored setting
/// at another value, as when a model lowers its level, ends that choice.
#[test]
fn a_restore_answer_that_changes_an_earlier_restored_setting_ends_that_choice() {
	let opus = choice("model", "opus");
	let (mut run, _, lines) = resumed(
		None,
		&[choice("effort", "high"), opus.clone()],
		options("sonnet", "low", false),
	);
	assert_eq!(lines[0]["params"], set_line("effort", json!("high")));
	let (signals, lines) = run.respond(2, json!({"configOptions": options("sonnet", "high", false)}));
	assert_eq!(lines[0]["params"], set_line("model", json!("opus")));
	assert!(!told(&signals), "{signals:?}");
	let (signals, lines) = run.respond(3, json!({"configOptions": options("opus", "low", false)}));
	assert_eq!(lines[0]["method"], "session/prompt");
	assert!(signals.contains(&remembered(&[opus])), "{signals:?}");
}

/// A remembered change refused for a missing sign-in fails the run as the
/// operator's model does. Nothing is told, and the stored choice stands for
/// the next start.
#[test]
fn a_sign_in_refusal_while_restoring_fails_the_run_and_keeps_the_choice() {
	let (mut run, _, lines) = resumed(None, &[toggle("think", true)], options("sonnet", "low", false));
	assert_eq!(lines[0]["params"], set_line("think", json!(true)));
	let (signals, lines) = run.refuse(2, rpc::AUTH_REQUIRED, "sign in");
	assert_eq!(signals, [Signal::Failure(FailureKind::SignIn, "sign in".into())]);
	assert_eq!(lines, Vec::<Value>::new());
	assert_eq!(
		run.client.remembered.standing(OLD.into()),
		remembered(&[toggle("think", true)]),
		"the refusal forgot the choice"
	);
}

/// The process ending while a remembered change is in flight forgets that
/// choice, since the change may be what ended it, and the log says so. A
/// process that ends at any other point forgets nothing.
#[test]
fn a_change_in_flight_when_the_process_ends_is_forgotten() {
	let high = choice("effort", "high");
	let (mut run, _, lines) = resumed(
		None,
		&[toggle("think", true), high.clone()],
		options("sonnet", "low", false),
	);
	assert_eq!(lines[0]["params"], set_line("think", json!(true)));
	let ending = run.client.ended();
	assert_eq!(ending.signals, [remembered(std::slice::from_ref(&high))]);
	assert_eq!(
		ending.logged,
		[format!(
			"session {OLD}: the agent stopped while taking back think set to on, so the bot no longer sets it"
		)]
	);
	let (mut run, _, lines) = resumed(None, &[high], options("sonnet", "high", false));
	assert_eq!(lines[0]["method"], "session/prompt");
	assert_eq!(run.client.ended(), Ending::default());
	assert_eq!(run.client.session(), Some(OLD), "the open session was let go");
}

#[test]
fn the_members_effort_wins_after_a_restart() {
	let (mut run, _) = Run::open(Setup {
		effort: Some("low".into()),
		resume: Some(Resume {
			id: OLD.into(),
			chosen: chosen(&[choice("effort", "high")]),
		}),
		..setup()
	});
	run.respond(0, initialized(false));
	let mut offered = options("sonnet", "low", false);
	offered[1]["category"] = json!("thought_level");
	let (_, lines) = run.respond(1, json!({"configOptions":offered}));
	assert_eq!(lines[0]["params"], set_line("effort", json!("high")));
	let (_, lines) = run.respond(2, json!({"configOptions":options("sonnet","high",false)}));
	assert_eq!(lines[0]["method"], "session/prompt");
}
