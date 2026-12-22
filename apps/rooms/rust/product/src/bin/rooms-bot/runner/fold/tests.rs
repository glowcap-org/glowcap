use super::*;
use crate::bot::harness::Tool;

fn fold(signals: Vec<Signal>) -> Fold {
	let mut fold = Fold::new();
	signals.into_iter().for_each(|signal| fold.apply(&signal));
	fold
}

fn step(act: Act) -> Signal {
	Signal::Step(Step::of(act))
}

#[test]
fn only_the_agents_own_prose_is_the_text_so_far() {
	let theirs = Signal::Step(Step::of(Act::Prose("sub".into())).within(Some("t")));
	let streamed = fold(vec![step(Act::Prose("a".into())), theirs, step(Act::Prose("b".into()))]);
	assert_eq!(streamed.text, "ab");
}

#[test]
fn a_step_of_the_agent_engages_a_line_the_harness_could_not_place_does_not() {
	assert!(
		!fold(vec![step(Act::Raw {
			name: String::new(),
			line: "{}".into(),
		})])
		.engaged
	);
	let begin = Act::Begin {
		key: "k".into(),
		tool: Tool::Run { command: "ls".into() },
	};
	assert!(fold(vec![step(begin)]).engaged);
	assert!(
		fold(vec![step(Act::Reasoning {
			message: None,
			text: "hm".into()
		})])
		.engaged
	);
	assert!(!fold(vec![Signal::Failure(FailureKind::Crash, "x".into())]).engaged);
}

#[test]
fn a_second_answer_follows_the_first_after_a_blank_line_within_the_one_bound() {
	let answers = |texts: &[&str]| fold(texts.iter().map(|text| Signal::Final((*text).into())).collect());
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
	let late = fold(vec![
		crash("retried"),
		Signal::Final("one".into()),
		crash("two failed"),
		Signal::Final("three".into()),
	]);
	assert_eq!(late.answer, None, "a later answer leaves the failed words unanswered");
	assert_eq!(late.failure, Some((FailureKind::Crash, "two failed".into())));
	let retried = fold(vec![crash("retry"), Signal::Final("one".into())]);
	assert_eq!(retried.answer.as_deref(), Some("one"));
}

#[test]
fn a_session_id_the_bot_keeps_is_short_and_printable_and_no_flag() {
	assert!(plausible_session("019a4b2c-77d0-7c52-a0d3-3f1bb0e1c9a7"));
	assert!(!plausible_session(&"a".repeat(MAX_SESSION_ID_BYTES + 1)));
	assert!(!plausible_session("a b") && !plausible_session("") && !plausible_session("--flag"));
}

/// A turn ends by the session it was asked to continue, then its answer,
/// then a failure it reported, then its exit: an answer stands over a
/// failing exit, and text the agent wrote answers only a clean exit.
#[test]
fn a_run_ends_by_its_session_then_its_answer_then_its_exit() {
	let decided =
		|signals: Vec<Signal>, code: Option<i32>, asked: Option<&str>| decide(&mut fold(signals), code, "boom", asked);
	let session = |id: &str| Signal::Session(id.into());
	let answered = || Signal::Final("done".into());
	assert_eq!(
		decided(vec![session("new"), answered()], Some(0), Some("old")),
		Finish::LostSession("expected session old but the harness reported new".into())
	);
	assert_eq!(
		decided(vec![session("old"), answered()], Some(1), Some("old")),
		Finish::Answered("done".into())
	);
	assert_eq!(
		decided(vec![step(Act::Prose("partial".into()))], Some(0), None),
		Finish::Answered("partial".into())
	);
	assert_eq!(
		decided(vec![step(Act::Prose("partial".into()))], Some(4), None),
		Finish::Failed(FailureKind::Crash, "boom".into())
	);
	assert!(matches!(
		decided(Vec::new(), Some(0), None),
		Finish::Failed(FailureKind::Crash, _)
	));
}

/// A run whose agent reported its session was heard, so a resume that then
/// fails is never taken for a silent one and retried fresh. A session no
/// agent could name is not a sign.
#[test]
fn a_reported_session_is_heard() {
	let crash = || Signal::Failure(FailureKind::Crash, "boom".into());
	assert!(fold(vec![Signal::Session("s1".into()), crash()]).engaged);
	assert!(!fold(vec![Signal::Session("a b".into()), crash()]).engaged);
}

/// Prose past what a reply can post is cut at the bound, on a character's
/// boundary, and the cut is noted.
#[test]
fn the_text_so_far_is_cut_at_the_bound_a_reply_can_post() {
	let piece = "é".repeat(1000);
	let pieces = (0..400).map(|_| step(Act::Prose(piece.clone()))).collect();
	let streamed = fold(pieces);
	assert!(streamed.text.len() <= MAX_ANSWER_BYTES && streamed.text.len() > MAX_ANSWER_BYTES - 4);
	assert_eq!(streamed.notes.len(), 1);
}
