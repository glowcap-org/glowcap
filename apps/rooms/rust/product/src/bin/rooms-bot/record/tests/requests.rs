//! A question or an approval opens as a request entry with its own control,
//! and settles once: with its answer, declined, or when the turn ends.
use super::*;
use crate::bot::harness::{Ask, Asking};
use rooms_application::live::transcript::{Answer, Request, Status};
use rooms_application::live::{Controls, Depth, Detail, Follow, Live, Share};

fn asked(key: &str, asking: Asking) -> Act {
	Act::Ask {
		key: key.into(),
		ask: Ask {
			asking,
			prompt: "Run the whole suite?".into(),
			choices: vec!["Yes".into(), "No".into()],
			free_text: false,
		},
	}
}

fn request(entry: &Entry) -> &Request {
	match body(entry) {
		Body::Request(request) => request,
		other => panic!("not a request: {other:?}"),
	}
}

fn yes() -> Answer {
	Answer {
		choice: Some(0),
		text: String::new(),
	}
}

#[test]
fn a_room_watch_shows_question_choices_but_withholds_approval_bodies_and_controls() {
	let mut record = record();
	act(&mut record, asked("question", Asking::Question), 10);
	act(&mut record, asked("approval", Asking::Approval), 20);
	let shown = record.transcript().shown(&Follow {
		share: Share {
			detail: Detail::Outline,
			controls: Controls::none(),
		},
		depth: Depth::Whole,
	});
	let question = &shown.entries()[1];
	assert_eq!(question.label.as_str(), "question");
	assert_eq!(request(question).choices, ["Yes", "No"]);
	assert!(request(question).control.is_none());
	assert!(matches!(shown.entries()[2].content, Content::Withheld));
}

#[test]
fn a_question_waits_under_its_own_control_and_settles_with_its_answer() {
	let mut record = record();
	act(&mut record, asked("7", Asking::Question), 10);
	let entry = last(&record);
	assert_eq!((entry.label.as_str(), entry.status), ("question", Status::Active));
	let (step, control) = (entry.id, request(entry).control.clone().unwrap());
	assert_eq!(control.word.as_str(), OPERATE);
	assert_eq!(
		record.waiting_on(step),
		Some((control.reference, Asking::Question)),
		"a reader names the question by its step, which every copy numbers"
	);
	assert_ne!(control.reference, STOP, "a request's control has a number of its own");
	assert_eq!(record.reserve(), Some(Held(control.reference.0 + 1)));
	let (key, shown) = record.request(control.reference).unwrap();
	assert_eq!((key, shown.choices.len()), ("7", 2));
	assert_eq!(
		record.transcript().head().progress,
		Progress::Waiting,
		"the turn waits on its asker while the question is open"
	);
	act(
		&mut record,
		Act::Settled {
			key: "7".into(),
			answer: Some(yes()),
		},
		20,
	);
	let entry = last(&record);
	assert_eq!((entry.status, entry.ended), (Status::Done, Some(20)));
	assert_eq!(request(entry).answer, Some(yes()));
	assert_eq!(request(entry).control, None);
	assert_eq!(record.waiting_on(step), None, "a settled question waits on no one");
	assert_eq!(record.transcript().head().progress, Progress::Working);
	assert!(
		record.request(control.reference).is_none(),
		"a settled request takes no call"
	);
	assert_eq!(replayed(&record.take()), *record.transcript());
}

#[test]
fn an_unconfirmed_answer_retires_its_control_without_recording_the_answer() {
	let mut record = record();
	act(&mut record, asked("previous", Asking::Question), 10);
	act(&mut record, asked("current", Asking::Question), 11);
	let entry = last(&record);
	let (step, control) = (entry.id, request(entry).control.clone().unwrap());
	act(&mut record, Act::AnswerUnconfirmed { key: "current".into() }, 20);
	let entry = last(&record);
	assert_eq!((entry.status, entry.ended), (Status::Failed, Some(20)));
	assert_eq!(request(entry).answer, Some(Answer::default()));
	assert_eq!(request(entry).control, None);
	assert!(record.request(control.reference).is_none());
	assert_eq!(record.waiting_on(step), None);
	assert_eq!(record.transcript().head().progress, Progress::Waiting);
	assert_eq!(replayed(&record.take()), *record.transcript());
}

#[test]
fn an_approval_is_the_operators_and_one_nobody_answered_is_declined() {
	let mut record = record();
	act(&mut record, asked("a", Asking::Approval), 10);
	let control = request(last(&record)).control.clone().unwrap();
	assert_eq!(
		(last(&record).label.as_str(), control.word.as_str()),
		("approval", OPERATE)
	);
	assert_eq!(
		record.waiting_on(last(&record).id),
		Some((control.reference, Asking::Approval))
	);
	assert_eq!(record.transcript().head().progress, Progress::Waiting);
	act(
		&mut record,
		Act::Settled {
			key: "a".into(),
			answer: None,
		},
		20,
	);
	assert_eq!(last(&record).status, Status::Declined);
	assert_eq!(request(last(&record)).answer, Some(Answer::default()));
	assert_eq!(replayed(&record.take()), *record.transcript());
}

#[test]
fn retrying_declines_waiting_requests() {
	let mut record = record();
	act(&mut record, asked("7", Asking::Question), 10);
	let (step, control) = (last(&record).id, request(last(&record)).control.clone().unwrap());
	record.retrying("the agent crashed", 20);
	assert!(
		record.request(control.reference).is_none(),
		"a request of the failed run is not answerable by the next run"
	);
	let entry = record.transcript().entry(step).unwrap();
	assert_eq!(entry.status, Status::Declined);
	assert_eq!(record.transcript().head().progress, Progress::Working);

	act(&mut record, Act::AgentAvailability { waiting: true }, 30);
	assert_eq!(record.transcript().head().progress, Progress::Waiting);
	assert_eq!(last(&record).title, "Waiting for the agent to become available.");
	act(&mut record, Act::AgentAvailability { waiting: false }, 40);
	assert_eq!(record.transcript().head().progress, Progress::Working);
	assert_eq!(replayed(&record.take()), *record.transcript());
}

#[test]
fn a_turn_that_ends_declines_what_still_waits() {
	let mut record = record();
	act(&mut record, asked("7", Asking::Question), 10);
	record.close(Ending::Stopped, 20);
	assert_eq!(last(&record).status, Status::Declined);
	assert_eq!(replayed(&record.take()), *record.transcript());
	assert_eq!(record.unplaced().refused, 0);
}
