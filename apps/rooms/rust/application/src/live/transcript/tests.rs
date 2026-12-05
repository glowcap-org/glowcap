//! The transcript kind's rules, one case at a time.
use super::*;
use crate::live::{
	Copied, Depth, Detail, Held, Linked, Live, Source,
	fixtures::{control, controls, entry, follow, head, word},
	laws::{self, Dice},
};
use crate::room::line_ref::LineRef;
use alloc::{boxed::Box, vec, vec::Vec};

mod admission;
mod generated;
mod sent;

type Tx = Transcript;

fn outlined(change: Change) -> Change {
	match change {
		Change::Open(mut entry) => {
			entry.outlined = true;
			Change::Open(entry)
		}
		other => other,
	}
}
fn text(text: &str) -> Body {
	Body::Text(text.into())
}
fn question(reference: u32) -> Body {
	Body::Request(Request {
		prompt: "Run the whole suite?".into(),
		choices: vec!["Yes".into(), "No".into()],
		free_text: false,
		answer: None,
		control: control("steer", reference),
	})
}
fn built(changes: impl IntoIterator<Item = Change>) -> Tx {
	let mut transcript = Tx::new(head()).unwrap();
	for change in changes {
		transcript.apply(change).unwrap();
	}
	transcript
}
fn body(transcript: &Tx, id: u32) -> &Content {
	&transcript.entry(EntryId(id)).unwrap().content
}

/// The change that opens an entry of `voice` that names `said`.
fn spoken(id: u32, voice: Voice, said: Option<LineRef>) -> Change {
	let Change::Open(mut opened) = entry(id, "asked", text("why")) else {
		unreachable!("a fixture entry opens")
	};
	opened.voice = voice;
	opened.said = said;
	Change::Open(opened)
}

#[test]
fn only_a_persons_entry_names_the_line_they_said() {
	let line = LineRef::new(4, "ann", 1_000).unwrap();
	let mut transcript = built([]);
	assert_eq!(transcript.apply(spoken(0, Voice::Person, Some(line.clone()))), Ok(()));
	assert_eq!(
		transcript.apply(spoken(1, Voice::Person, None)),
		Ok(()),
		"a prompt, or a direct line its author numbered none, names no line"
	);
	assert_eq!(
		transcript.apply(spoken(2, Voice::Producer, Some(line.clone()))),
		Err(Refusal::Said)
	);
	assert_eq!(
		transcript.entry(EntryId(0)).and_then(|entry| entry.said.clone()),
		Some(line)
	);
	assert!(transcript.entry(EntryId(2)).is_none());
	let json = serde_json::to_string(transcript.entry(EntryId(1)).unwrap()).unwrap();
	assert!(!json.contains("said"), "an entry with none writes none: {json}");
}

#[test]
fn an_entry_changes_in_place() {
	let id = EntryId(0);
	let mut transcript = built([entry(0, "run", text("compiling"))]);
	transcript
		.apply(Change::Append {
			id,
			text: "\nfinished".into(),
		})
		.unwrap();
	transcript
		.apply(Change::Retitle {
			id,
			title: "zig build test".into(),
		})
		.unwrap();
	transcript
		.apply(Change::Move {
			id,
			status: Status::Done,
			at: 250,
		})
		.unwrap();
	let entry = transcript.entry(id).unwrap();
	assert_eq!(entry.content, Content::Body(text("compiling\nfinished")));
	assert_eq!(
		(entry.title.as_str(), entry.status, entry.ended),
		("zig build test", Status::Done, Some(250))
	);
	assert_eq!(transcript.bytes(), "compiling\nfinished".len());
	let back = Change::Move {
		id,
		status: Status::Active,
		at: 300,
	};
	assert_eq!(transcript.apply(back), Err(Refusal::Order));
	assert_eq!(transcript.apply(Change::Trim { id: EntryId(9) }), Err(Refusal::Unknown));
}

#[test]
fn an_entry_takes_a_later_identity_than_every_entry_before_it() {
	let mut transcript = built([entry(3, "said", text(""))]);
	assert_eq!(transcript.apply(entry(3, "said", text(""))), Err(Refusal::Identity));
	assert_eq!(transcript.apply(entry(2, "said", text(""))), Err(Refusal::Identity));
	transcript.apply(entry(7, "said", text(""))).unwrap();
	transcript.apply(entry(8, "said", text(""))).unwrap();
	transcript.apply(Change::Forget { id: EntryId(7) }).unwrap();
	assert_eq!(transcript.apply(entry(7, "said", text(""))), Err(Refusal::Identity));
	assert_eq!(transcript.gone(), 1);
}

#[test]
fn a_request_is_answered_once() {
	let id = EntryId(0);
	let mut transcript = built([entry(0, "question", question(5))]);
	let settle = |choice, status| Change::Settle {
		id,
		answer: Answer {
			choice: Some(choice),
			text: String::new(),
		},
		status,
		at: 400,
	};
	assert_eq!(transcript.apply(settle(2, Status::Done)), Err(Refusal::Answer));
	assert_eq!(transcript.apply(settle(0, Status::Failed)), Err(Refusal::Answer));
	let typed = |text: &str, status| Change::Settle {
		id,
		answer: Answer {
			choice: None,
			text: text.into(),
		},
		status,
		at: 400,
	};
	// It offers no free text, and an answer with nothing in it is not one.
	assert_eq!(transcript.apply(typed("maybe", Status::Done)), Err(Refusal::Answer));
	assert_eq!(transcript.apply(typed("", Status::Done)), Err(Refusal::Answer));
	// A request nobody answered is declined.
	let mut unanswered = transcript.clone();
	unanswered.apply(typed("", Status::Declined)).unwrap();
	assert_eq!(unanswered.entry(id).unwrap().status, Status::Declined);
	// A request settles only with its answer, never by a bare status.
	let bare = Change::Move {
		id,
		status: Status::Done,
		at: 400,
	};
	assert_eq!(transcript.apply(bare), Err(Refusal::Form));
	transcript.apply(settle(1, Status::Done)).unwrap();
	let Content::Body(Body::Request(request)) = body(&transcript, 0) else {
		panic!("the request is still a request");
	};
	assert_eq!(request.answer.as_ref().unwrap().choice, Some(1));
	assert_eq!(request.control, None);
	assert_eq!(transcript.apply(settle(0, Status::Done)), Err(Refusal::Settled));
	let rewrite = Change::Rewrite { id, body: question(6) };
	assert_eq!(transcript.apply(rewrite), Err(Refusal::Form));
}

#[test]
fn a_link_to_a_child_stands_as_its_entry_opened() {
	let child = |number| {
		Body::Child(Linked {
			kind: word("terminal"),
			reference: Held(number),
		})
	};
	let mut transcript = built([entry(0, "run", child(4)), entry(1, "said", text("hi"))]);
	let rewrite = |id, body| Change::Rewrite { id: EntryId(id), body };
	assert_eq!(transcript.apply(rewrite(0, child(3))), Err(Refusal::Form));
	assert_eq!(transcript.apply(rewrite(0, text("gone"))), Err(Refusal::Form));
	assert_eq!(transcript.apply(rewrite(1, child(3))), Err(Refusal::Form));
	assert_eq!(transcript.apply(Change::Trim { id: EntryId(0) }), Err(Refusal::Form));
	assert_eq!(transcript.apply(rewrite(1, text("hello"))), Ok(()));
}

#[test]
fn a_call_answers_or_declines_only_in_the_form_its_verb_takes() {
	let answer = |choice, text: &str| {
		Some(Reply::Answer(Answer {
			choice,
			text: text.into(),
		}))
	};
	assert_eq!(Reply::called(ANSWER, br#"{"choice":1,"text":""}"#), answer(Some(1), ""));
	assert_eq!(
		Reply::called(ANSWER, br#"{"choice":null,"text":"later"}"#),
		answer(None, "later")
	);
	assert_eq!(Reply::called(ANSWER, br#"{"choice":1,"text":"","more":0}"#), None);
	assert_eq!(Reply::called(ANSWER, b""), None);
	assert_eq!(Reply::called(DECLINE, b""), Some(Reply::Decline));
	assert_eq!(Reply::called(DECLINE, b"no"), None);
	assert_eq!(Reply::called(STOP, b""), None);
	let Body::Request(request) = question(4) else {
		panic!("a question is a request");
	};
	let offered = |choice, text: &str| Answer {
		choice,
		text: text.into(),
	};
	assert!(request.takes(&offered(Some(1), "")));
	assert!(!request.takes(&offered(Some(2), "")), "past the choices");
	assert!(!request.takes(&offered(None, "")), "an empty answer is a decline");
}

fn asking(prompt_bytes: usize) -> Body {
	Body::Request(Request {
		prompt: "x".repeat(prompt_bytes),
		choices: Vec::new(),
		free_text: true,
		answer: None,
		control: control("steer", 5),
	})
}

#[test]
fn a_request_that_was_opened_can_always_be_answered() {
	// The longest request leaves room for the longest answer.
	let longest = MAX_BODY_BYTES - MAX_ANSWER_BYTES;
	let mut transcript = Tx::new(head()).unwrap();
	assert_eq!(
		transcript.apply(entry(0, "question", asking(longest + 1))),
		Err(Refusal::Size)
	);
	transcript.apply(entry(0, "question", asking(longest))).unwrap();
	let answer = |bytes: usize| Change::Settle {
		id: EntryId(0),
		answer: Answer {
			choice: None,
			text: "y".repeat(bytes),
		},
		status: Status::Done,
		at: 400,
	};
	assert_eq!(transcript.apply(answer(MAX_ANSWER_BYTES + 1)), Err(Refusal::Size));
	transcript.apply(answer(MAX_ANSWER_BYTES)).unwrap();
	assert_eq!(transcript.check(), Ok(()));
	assert_eq!(transcript.bytes(), MAX_BODY_BYTES);
}

#[test]
fn a_request_waiting_for_its_answer_is_never_given_up() {
	let big = || text(&"x".repeat(MAX_BODY_BYTES));
	let mut out = Vec::new();
	// It is the oldest body, and the next oldest is trimmed in its place.
	let mut source = Source::new(built([entry(0, "question", question(5))])).unwrap();
	for id in 1..=(MAX_BYTES / MAX_BODY_BYTES) as u32 {
		source.change(entry(id, "run", big()), &mut out).unwrap();
	}
	assert!(matches!(body(source.state(), 0), Content::Body(Body::Request(_))));
	assert_eq!(body(source.state(), 1), &Content::Trimmed);
	// It is the oldest entry, and the next oldest is forgotten in its place.
	let mut source = Source::new(built([entry(0, "question", question(5))])).unwrap();
	for id in 1..=MAX_ENTRIES as u32 {
		source.change(entry(id, "tool", text("")), &mut out).unwrap();
	}
	let state = source.state();
	assert!(state.entry(EntryId(0)).is_some() && state.entry(EntryId(1)).is_none());
	let waiting = EntryId(0);
	assert_eq!(
		source.change(Change::Trim { id: waiting }, &mut out),
		Err(Refusal::Waiting)
	);
	assert_eq!(
		source.change(Change::Forget { id: waiting }, &mut out),
		Err(Refusal::Waiting)
	);
	// Closing ends the wait: the request's control goes with the head's.
	source
		.change(Change::Progress(Progress::Closed(Ending::Lost)), &mut out)
		.unwrap();
	assert_eq!(
		source.change(Change::Trim { id: waiting }, &mut out),
		Err(Refusal::Closed)
	);
	let Content::Body(Body::Request(request)) = body(source.state(), 0) else {
		panic!("the request is still a request");
	};
	assert_eq!(request.control, None);
	let mut held = built([entry(0, "question", question(5))]);
	held.head = source.state().head().clone();
	assert_eq!(
		held.check(),
		Err(Refusal::Closed),
		"a closed transcript holds a control"
	);
}

#[test]
fn a_producer_opens_an_entry_with_its_body() {
	// An entry without its body is what a share shows a copy, so a copy
	// takes one and a source does not.
	let withheld = |id| match entry(id, "question", question(5)) {
		Change::Open(mut entry) => {
			entry.content = Content::Withheld;
			Change::Open(entry)
		}
		other => other,
	};
	let mut source = Source::new(Tx::new(head()).unwrap()).unwrap();
	assert_eq!(source.change(withheld(0), &mut Vec::new()), Err(Refusal::Form));
	let mut copy = Tx::new(head()).unwrap();
	copy.apply(withheld(0)).unwrap();
	// The copy holds no request to answer, so it is sent the status alone.
	let settle = Change::Settle {
		id: EntryId(0),
		answer: Answer {
			choice: Some(0),
			text: String::new(),
		},
		status: Status::Done,
		at: 400,
	};
	assert_eq!(copy.apply(settle), Err(Refusal::Form));
}

#[test]
fn a_copy_holds_a_control_only_when_its_share_includes_the_word() {
	let mut source = built([outlined(entry(0, "question", question(5)))]);
	source.apply(Change::Stop(control("operate", 2))).unwrap();
	let request_control = |transcript: &Tx| match body(transcript, 0) {
		Content::Body(Body::Request(request)) => request.control.clone(),
		other => panic!("{other:?}"),
	};
	for depth in [Depth::Brief, Depth::Whole] {
		let watch = source.shown(&follow(Detail::Full, &[], depth));
		assert_eq!(watch.head().stop, None);
		assert_eq!(request_control(&watch), None);
		let steer = source.shown(&follow(Detail::Outline, &["steer"], depth));
		assert_eq!(steer.head().stop, None);
		assert_eq!(request_control(&steer), control("steer", 5));
		let operate = source.shown(&follow(Detail::Outline, &["steer", "operate"], depth));
		assert_eq!(operate.head().stop, control("operate", 2));
	}
}

#[test]
fn outline_shows_no_body_outside_the_outline_but_each_link_to_a_child() {
	let source = built([
		entry(0, "read", text("the operator's file")),
		outlined(entry(1, "said", text("I found the cause."))),
		entry(2, "approval", question(5)),
		entry(
			3,
			"nested",
			Body::Child(Linked {
				kind: word("transcript"),
				reference: Held(9),
			}),
		),
	]);
	let outline = source.shown(&follow(Detail::Outline, &["steer"], Depth::Whole));
	assert_eq!(body(&outline, 0), &Content::Withheld);
	assert_eq!(body(&outline, 1), &Content::Body(text("I found the cause.")));
	assert_eq!(body(&outline, 2), &Content::Withheld);
	// The child shows itself as the share shows it, so its link is shown.
	let child = body(&source, 3).clone();
	assert_eq!(body(&outline, 3), &child);
	assert_eq!(outline.bytes(), "I found the cause.".len());
	let titles = |transcript: &Tx| {
		transcript
			.entries()
			.iter()
			.map(|entry| entry.title.clone())
			.collect::<Vec<_>>()
	};
	assert_eq!(titles(&outline), titles(&source));
	// Full detail shows every body to a follower that opened the object.
	assert_eq!(
		source.shown(&follow(Detail::Full, &[], Depth::Whole)).entries()[0],
		source.entries()[0]
	);
	// A line's follower holds the outline whatever its share.
	let line = source.shown(&follow(Detail::Full, &[], Depth::Brief));
	assert_eq!(line, source.shown(&follow(Detail::Outline, &[], Depth::Brief)));
	assert_eq!(body(&line, 3), &child);
}

#[test]
fn brief_is_the_head_the_last_outline_entry_and_the_newest() {
	let said = |id| outlined(entry(id, "said", text("words")));
	let step = |id| entry(id, "run", text("output"));
	let line = follow(Detail::Outline, &[], Depth::Brief);
	let ids = |brief: &Tx| brief.entries().iter().map(|entry| entry.id.0).collect::<Vec<_>>();
	let source = built([said(0), step(1), said(2), step(3), step(4), step(5)]);
	let brief = source.shown(&line);
	assert_eq!((ids(&brief), brief.gone()), (vec![2, 5], 4));
	assert_eq!(brief.head().title, source.head().title);
	Live::check(&brief).unwrap();
	// A step takes the newest entry's place, and what was last said stays.
	let mut sent = Vec::new();
	source.shown_change(&step(6), &line, &mut sent);
	assert!(
		matches!(&sent[..], [Change::Open(_), Change::Forget { id: EntryId(5) }]),
		"{sent:?}"
	);
	// Words take the place of both.
	sent.clear();
	source.shown_change(&said(6), &line, &mut sent);
	let forgotten = [Change::Forget { id: EntryId(2) }, Change::Forget { id: EntryId(5) }];
	assert!(
		matches!(&sent[..], [Change::Open(_), rest @ ..] if rest == forgotten),
		"{sent:?}"
	);
	// The newest entry alone, when it is the last said or nothing was.
	assert_eq!(ids(&built([said(0), step(1), said(2)]).shown(&line)), [2]);
	assert_eq!(ids(&built([step(0), step(1)]).shown(&line)), [1]);
}

#[test]
fn a_full_transcript_trims_its_oldest_settled_bodies_and_says_so() {
	let big = || text(&"x".repeat(MAX_BODY_BYTES));
	let mut source = Source::new(Tx::new(head()).unwrap()).unwrap();
	// A share that shows everything, so the copy equals the source itself.
	let (reader, snapshot) = source.follow(follow(Detail::Full, &["steer"], Depth::Whole)).unwrap();
	let mut copy = Some(Copied::new(snapshot).unwrap());
	assert_eq!(source.settled(reader), None);
	// Each change reaches the reader as one step, which it settles.
	let mut change = |source: &mut Source<Tx>, change| {
		let mut out = Vec::new();
		source.change(change, &mut out)?;
		let step = out.remove(0).step;
		copy = copy.take().map(|copy| copy.step(step.clone()).unwrap());
		assert_eq!(source.settled(reader), None);
		assert_eq!(copy.as_ref().unwrap().state(), source.state());
		Ok::<_, Refusal>(step.changes)
	};
	let filled = (MAX_BYTES / MAX_BODY_BYTES) as u32;
	for id in 0..filled {
		change(&mut source, entry(id, "run", big())).unwrap();
	}
	// Entry 0 is still working and entry 1 is done, so 1 gives up its body.
	let done = Change::Move {
		id: EntryId(1),
		status: Status::Done,
		at: 500,
	};
	change(&mut source, done).unwrap();
	let sent = change(&mut source, entry(filled, "run", big())).unwrap();
	assert_eq!(sent[0], Change::Trim { id: EntryId(1) });
	assert_eq!(body(source.state(), 1), &Content::Trimmed);
	assert_eq!(body(source.state(), 0), &Content::Body(big()));
	assert_eq!(source.state().bytes(), MAX_BYTES);
	// With nothing settled left, the oldest unsettled body goes.
	let sent = change(&mut source, entry(filled + 1, "run", big())).unwrap();
	assert_eq!(sent[0], Change::Trim { id: EntryId(0) });
	let append = Change::Append {
		id: EntryId(0),
		text: "more".into(),
	};
	assert_eq!(change(&mut source, append), Err(Refusal::Form));
}

#[test]
fn a_transcript_at_its_count_forgets_its_oldest_settled_entry() {
	let mut source = Source::new(Tx::new(head()).unwrap()).unwrap();
	let mut out = Vec::new();
	for id in 0..MAX_ENTRIES as u32 {
		source.change(entry(id, "tool", text("")), &mut out).unwrap();
	}
	let done = Change::Move {
		id: EntryId(2),
		status: Status::Done,
		at: 500,
	};
	source.change(done, &mut out).unwrap();
	source.change(entry(900, "tool", text("")), &mut out).unwrap();
	let state = source.state();
	assert_eq!((state.entries().len(), state.gone()), (MAX_ENTRIES, 1));
	assert!(state.entry(EntryId(2)).is_none() && state.entry(EntryId(0)).is_some());
	// With nothing settled, the oldest goes.
	source.change(entry(901, "tool", text("")), &mut out).unwrap();
	assert!(source.state().entry(EntryId(0)).is_none());
	// A brief follower holds the newest entry and the last one marked as
	// outline, and they stay.
	let newest = Change::Forget { id: EntryId(901) };
	assert_eq!(source.change(newest, &mut out), Err(Refusal::Order));
	source.change(outlined(entry(902, "said", text(""))), &mut out).unwrap();
	source.change(entry(903, "tool", text("")), &mut out).unwrap();
	let said = Change::Forget { id: EntryId(902) };
	assert_eq!(source.change(said, &mut out), Err(Refusal::Order));
}

#[test]
fn a_closed_transcript_drops_its_controls_and_takes_no_change() {
	let mut transcript = built([entry(0, "said", text("done")), entry(1, "said", text(""))]);
	transcript
		.apply(Change::Progress(Progress::Closed(Ending::Lost)))
		.unwrap();
	assert_eq!(transcript.head().stop, None);
	let closed = transcript.clone();
	for change in [
		Change::Title("again".into()),
		Change::Progress(Progress::Working),
		Change::Stop(None),
		entry(2, "said", text("")),
		Change::Append {
			id: EntryId(0),
			text: "x".into(),
		},
		Change::Trim { id: EntryId(1) },
		Change::Forget { id: EntryId(0) },
	] {
		assert_eq!(transcript.apply(change), Err(Refusal::Closed));
	}
	assert_eq!(
		transcript, closed,
		"a refused change leaves the closed transcript as it was"
	);
}

#[test]
fn an_idle_transcript_keeps_only_its_stop_and_still_closes() {
	let mut transcript = built([entry(0, "ask", question(3)), entry(1, "said", text(""))]);
	transcript.apply(Change::Progress(Progress::Idle)).unwrap();
	assert_eq!(transcript.head().stop, control("steer", 2));
	let request_control = |transcript: &Tx| match &transcript.entries()[0].content {
		Content::Body(Body::Request(request)) => request.control.clone(),
		_ => unreachable!("entry 0 is the question"),
	};
	assert_eq!(request_control(&transcript), None);
	for change in [
		entry(2, "ask", question(4)),
		Change::Rewrite {
			id: EntryId(1),
			body: question(5),
		},
	] {
		assert_eq!(transcript.apply(change), Err(Refusal::Idle));
	}
	for progress in [Progress::Working, Progress::Waiting] {
		assert_eq!(transcript.apply(Change::Progress(progress)), Err(Refusal::Idle));
	}
	transcript.apply(Change::Progress(Progress::Idle)).unwrap();
	transcript.apply(entry(2, "said", text("still running"))).unwrap();
	transcript.apply(Change::Stop(None)).unwrap();
	transcript.apply(Change::Stop(control("steer", 2))).unwrap();
	transcript
		.apply(Change::Progress(Progress::Closed(Ending::Stopped)))
		.unwrap();
	assert!(transcript.closed());
	assert_eq!(transcript.head().stop, None);
	let mut held = head();
	held.progress = Progress::Idle;
	assert!(Tx::new(held.clone()).is_ok());
	held.progress = Progress::Closed(Ending::Done);
	assert_eq!(Tx::new(held).err(), Some(Refusal::Closed));
}

#[test]
fn text_a_reader_sees_in_a_narrow_place_is_one_plain_line() {
	let mut transcript = built([entry(0, "said", text(""))]);
	let retitle = |title: &str| Change::Retitle {
		id: EntryId(0),
		title: title.into(),
	};
	assert_eq!(transcript.apply(retitle("two\nlines")), Err(Refusal::Text));
	assert_eq!(transcript.apply(retitle("right\u{202e}left")), Err(Refusal::Text));
	assert_eq!(
		transcript.apply(retitle(&"t".repeat(MAX_TITLE_BYTES + 1))),
		Err(Refusal::Size)
	);
	assert_eq!(transcript.apply(Change::Title("a\tb".into())), Err(Refusal::Text));
	let long = Change::Append {
		id: EntryId(0),
		text: "x".repeat(MAX_BODY_BYTES + 1),
	};
	assert_eq!(transcript.apply(long), Err(Refusal::Size));
	let mut named = head();
	named.producer = "p".repeat(MAX_PRODUCER_BYTES + 1);
	assert_eq!(Tx::new(named), Err(Refusal::Size));
}

#[test]
fn the_words_a_page_reads_are_the_words_the_state_serializes() {
	fn said(value: impl serde::Serialize) -> String {
		serde_json::to_string(&value).unwrap()
	}
	let quoted = |word: &str| alloc::format!("\"{word}\"");
	for status in Status::ALL {
		assert_eq!(said(status), quoted(status.word()));
	}
	for state in ItemState::ALL {
		assert_eq!(said(state), quoted(state.word()));
	}
	for ending in Ending::ALL {
		assert_eq!(said(ending), quoted(ending.word()));
	}
	for progress in Progress::ALL {
		let spelled = match progress {
			Progress::Closed(ending) => alloc::format!("{{\"closed\":{}}}", quoted(ending.word())),
			open => quoted(open.word()),
		};
		assert_eq!(said(progress), spelled);
	}
}
