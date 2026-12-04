use super::*;
use crate::bot::harness::Tool;

fn fold(delta: bool, signals: Vec<Signal>) -> Fold {
	let mut fold = Fold::new(delta);
	signals.into_iter().for_each(|signal| fold.apply(&signal));
	fold
}

fn step(act: Act) -> Signal {
	Signal::Step(Step::of(act))
}

#[test]
fn only_the_agents_own_prose_is_the_text_so_far() {
	let theirs = Signal::Step(Step::of(Act::Prose("sub".into())).within(Some("t")));
	let whole = fold(
		false,
		vec![step(Act::Prose("a".into())), theirs, step(Act::Prose("ab".into()))],
	);
	assert_eq!(whole.text, "ab");
	let theirs = Signal::Step(Step::of(Act::Prose("sub".into())).within(Some("t")));
	let streamed = fold(
		true,
		vec![step(Act::Prose("a".into())), theirs, step(Act::Prose("b".into()))],
	);
	assert_eq!(streamed.text, "ab");
}

#[test]
fn a_step_of_the_agent_engages_a_line_the_harness_could_not_place_does_not() {
	assert!(
		!fold(
			false,
			vec![step(Act::Raw {
				name: String::new(),
				line: "{}".into(),
			})]
		)
		.engaged
	);
	let begin = Act::Begin {
		key: "k".into(),
		tool: Tool::Run { command: "ls".into() },
	};
	assert!(fold(false, vec![step(begin)]).engaged);
	assert!(fold(false, vec![step(Act::Reasoning("hm".into()))]).engaged);
	assert!(!fold(false, vec![Signal::Failure(FailureKind::Crash, "x".into())]).engaged);
}

#[test]
fn a_second_answer_follows_the_first_after_a_blank_line_within_the_one_bound() {
	let answers = |texts: &[&str]| fold(false, texts.iter().map(|text| Signal::Final((*text).into())).collect());
	assert_eq!(answers(&["one", "two"]).answer.as_deref(), Some("one\n\ntwo"));
	assert_eq!(answers(&["one", ""]).answer.as_deref(), Some("one"));
	assert_eq!(answers(&["", "two"]).answer.as_deref(), Some("two"));
	let long = "a".repeat(MAX_ANSWER_BYTES);
	let both = answers(&[&long, "two"]);
	assert_eq!(both.answer.as_ref().map(String::len), Some(MAX_ANSWER_BYTES));
	assert_eq!(both.notes.len(), 1);
}

#[test]
fn a_failure_after_an_answer_fails_the_turn_and_one_before_it_does_not() {
	let crash = |detail: &str| Signal::Failure(FailureKind::Crash, detail.into());
	let late = fold(
		false,
		vec![
			crash("retried"),
			Signal::Final("one".into()),
			crash("two failed"),
			Signal::Final("three".into()),
		],
	);
	assert_eq!(late.answer, None, "a later answer leaves the failed words unanswered");
	assert_eq!(late.failure, Some((FailureKind::Crash, "two failed".into())));
	let retried = fold(false, vec![crash("retry"), Signal::Final("one".into())]);
	assert_eq!(retried.answer.as_deref(), Some("one"));
}

#[test]
fn a_session_id_the_bot_keeps_is_short_and_printable_and_no_flag() {
	assert!(plausible_session("019a4b2c-77d0-7c52-a0d3-3f1bb0e1c9a7"));
	assert!(!plausible_session(&"a".repeat(MAX_SESSION_ID_BYTES + 1)));
	assert!(!plausible_session("a b") && !plausible_session("") && !plausible_session("--flag"));
}
