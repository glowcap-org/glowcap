//! Request capacity, reference identity and time at admission.
use super::*;

#[test]
fn admitted_waiting_requests_can_settle_at_the_transcript_limit() {
	let mut source = Source::new(built([])).unwrap();
	let mut out = Vec::new();
	let count = (MAX_BYTES / MAX_BODY_BYTES) as u32;
	let waiting = |id| {
		entry(
			id,
			"question",
			Body::Request(Request {
				prompt: "q".repeat(MAX_BODY_BYTES - MAX_ANSWER_BYTES),
				choices: Vec::new(),
				free_text: true,
				answer: None,
				control: control("steer", id + 10),
			}),
		)
	};
	for id in 0..count {
		source.change(waiting(id), &mut out).unwrap();
	}
	assert_eq!(source.state().body_budget(), MAX_BYTES);
	assert_eq!(source.change(waiting(count), &mut out), Err(Refusal::Full));
	for id in 0..count {
		source
			.change(
				Change::Settle {
					id: EntryId(id),
					answer: Answer {
						choice: None,
						text: "a".repeat(MAX_ANSWER_BYTES),
					},
					status: Status::Done,
					at: 400,
				},
				&mut out,
			)
			.unwrap();
	}
	assert_eq!(source.state().bytes(), MAX_BYTES);
}

#[test]
fn one_number_has_one_role_and_control_word_per_revision() {
	let mut transcript = built([]);
	let child = Linked {
		kind: word("terminal"),
		reference: Held(2),
	};
	let link = entry(0, "command", Body::Child(child.clone()));
	assert_eq!(transcript.apply(link), Err(Refusal::Reference));
	let mut question = question(2);
	let Body::Request(ref mut request) = question else {
		panic!("question fixture")
	};
	request.control = control("answer", 2);
	assert_eq!(
		transcript.apply(entry(0, "question", question)),
		Err(Refusal::Reference)
	);
	transcript.head.within = Some(child);
	assert_eq!(transcript.check(), Err(Refusal::Reference));
}

#[test]
fn transcript_times_fit_the_browser_integer_range() {
	let mut transcript = built([entry(0, "run", text("started"))]);
	let end = |at| Change::Move {
		id: EntryId(0),
		status: Status::Done,
		at,
	};
	assert_eq!(transcript.apply(end(MAX_MOMENT + 1)), Err(Refusal::Time));
	transcript.apply(end(MAX_MOMENT)).unwrap();
	assert_eq!(transcript.check(), Ok(()));
	transcript.entries[0].began = MAX_MOMENT + 1;
	assert_eq!(transcript.check(), Err(Refusal::Time));
}

#[test]
fn a_source_cannot_start_with_withheld_entries() {
	let transcript = built([entry(0, "run", text("output"))]);
	let held = transcript.shown(&follow(Detail::Outline, &[], Depth::Whole));
	assert!(held.check().is_ok());
	assert!(matches!(Source::new(held), Err(Refusal::Form)));
}
