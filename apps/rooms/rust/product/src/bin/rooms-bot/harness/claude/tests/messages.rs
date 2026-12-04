//! Messages said to a harness that keeps reading them, and the result that
//! names the ones it answered.
use super::*;

const STEERED: &str = include_str!("../../../../../../tests/bot_harness/claude/steered.jsonl");

/// Recorded reading messages, with a second one sent while the first one's
/// command ran. The harness folds it into the work and answers both at once.
#[test]
fn a_message_sent_while_the_harness_works_is_answered_with_the_one_before_it() {
	let signals = replay(&claude(), STEERED);
	let answered = [
		"aaaaaaaa-1111-4111-8111-111111111111",
		"bbbbbbbb-2222-4222-8222-222222222222",
	];
	assert!(
		matches!(&signals[..], [.., Signal::Final(text), Signal::Answered(Some(ids))]
			if text == "finished steered" && ids[..] == answered),
		"{signals:?}"
	);
	let taken: Vec<&Signal> = signals
		.iter()
		.filter(|signal| matches!(signal, Signal::Taken(_)))
		.collect();
	assert_eq!(
		taken,
		answered.map(|id| Signal::Taken(id.into())).iter().collect::<Vec<_>>()
	);
	let raw = |signal: &Signal| {
		matches!(
			signal,
			Signal::Step(Step {
				act: Act::Raw { .. },
				..
			})
		)
	};
	assert!(!signals.iter().any(raw), "{signals:?}");
}

#[test]
fn a_message_is_one_line_the_harness_names_back_in_the_result_that_answers_it() {
	let line = say("11111111-2222-4333-8444-555555555555", "two\nlines");
	assert!(line.ends_with('\n') && !line.trim_end().contains('\n'), "{line:?}");
	let message: Value = serde_json::from_str(&line).unwrap();
	assert_eq!(
		message,
		serde_json::json!({
			"type": "user",
			"message": {"role": "user", "content": "two\nlines"},
			"parent_tool_use_id": null,
			"uuid": "11111111-2222-4333-8444-555555555555",
		})
	);
	let answered = || Signal::Answered(Some(vec!["11111111-2222-4333-8444-555555555555".into()]));
	let line = r#"{"type":"result","subtype":"success","is_error":false,"result":"done","user_message_uuids":["11111111-2222-4333-8444-555555555555"]}"#;
	assert_eq!(claude().read(line), vec![Signal::Final("done".into()), answered()]);
	// A failed answer names its messages too, so the run ends on it.
	let line = r#"{"type":"result","subtype":"error_max_turns","is_error":true,"errors":["Reached maximum number of turns (1)"],"user_message_uuids":["11111111-2222-4333-8444-555555555555"]}"#;
	assert_eq!(
		claude().read(line),
		vec![
			Signal::Failure(FailureKind::Crash, "Reached maximum number of turns (1)".into()),
			answered()
		]
	);
	// A message is taken when it starts, and a result that names none
	// answered every message taken.
	let started =
		r#"{"type":"command_lifecycle","command_uuid":"11111111-2222-4333-8444-555555555555","state":"started"}"#;
	assert_eq!(
		claude().read(started),
		vec![Signal::Taken("11111111-2222-4333-8444-555555555555".into())]
	);
	assert_eq!(claude().read(r#"{"type":"result"}"#), vec![Signal::Answered(None)]);
}
