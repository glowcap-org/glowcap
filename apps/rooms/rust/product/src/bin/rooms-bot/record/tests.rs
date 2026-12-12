use super::*;
use crate::bot::harness::{Edit, Tool};
use rooms_application::live::transcript::{Item, ItemState, MAX_BODY_BYTES, MAX_ENTRIES};

mod closing;
mod commands;
mod no_reply;
mod property;
mod requests;
mod session;
mod stopping;
mod subagents;
mod tool_uses;

const TITLE: &str = "Turn";
const PRODUCER: &str = "claude";

fn places() -> Places {
	Places {
		workdir: "/work".into(),
		home: "/bot".into(),
		inbox: None,
	}
}

fn record() -> Record {
	Record::new(TITLE, PRODUCER, ("Say hi", None), places(), Vec::new()).unwrap()
}

/// The state a session's source reaches from the changes a record handed out
/// for its own transcript.
fn replayed(outs: &[Out]) -> Transcript {
	replayed_as(PRODUCER, outs)
}

fn replayed_as(producer: &str, outs: &[Out]) -> Transcript {
	let mut source = Source::new(Transcript::new(opening(TITLE, producer).unwrap()).unwrap()).unwrap();
	for out in outs {
		if let Out::Own(change) = out {
			source.change(change.clone(), &mut Vec::new()).unwrap();
		}
	}
	source.state().clone()
}

/// The subagents' transcripts a session holds from what a record handed out,
/// by number. Each opens before anything changes it.
fn replayed_under(outs: &[Out]) -> std::collections::BTreeMap<u32, Transcript> {
	let mut under = std::collections::BTreeMap::new();
	for out in outs {
		match out {
			Out::Own(_) => {}
			Out::Open { number, state } => {
				let opened = under.insert(number.0, Source::new((**state).clone()).unwrap());
				assert!(opened.is_none(), "a number opens once");
			}
			Out::Under { number, change } => {
				let source = under.get_mut(&number.0).expect("a transcript opens before it changes");
				source.change(change.clone(), &mut Vec::new()).unwrap();
			}
		}
	}
	under
		.into_iter()
		.map(|(number, source)| (number, source.state().clone()))
		.collect()
}

fn act(record: &mut Record, act: Act, at: u64) {
	record.step(Step::of(act), false, at);
}

fn begin(key: &str, tool: Tool) -> Act {
	Act::Begin { key: key.into(), tool }
}

fn run(command: &str) -> Tool {
	Tool::Run {
		command: command.into(),
	}
}

fn end(key: &str, failed: bool, result: &str) -> Act {
	Act::End {
		key: key.into(),
		failed,
		result: result.into(),
		cut: false,
	}
}

/// An end whose harness kept less than the tool wrote.
fn cut_end(key: &str, failed: bool, result: &str) -> Act {
	Act::End {
		key: key.into(),
		failed,
		result: result.into(),
		cut: true,
	}
}

fn prose(record: &mut Record, text: &str, delta: bool, at: u64) {
	record.step(Step::of(Act::Prose(text.into())), delta, at);
}

fn entries(record: &Record) -> &[Entry] {
	record.transcript().entries()
}

fn last(record: &Record) -> &Entry {
	entries(record).last().unwrap()
}

fn body(entry: &Entry) -> &Body {
	match &entry.content {
		Content::Body(body) => body,
		other => panic!("no body: {other:?}"),
	}
}

fn text(entry: &Entry) -> &str {
	match body(entry) {
		Body::Text(text) | Body::Data(text) => text,
		other => panic!("not text: {other:?}"),
	}
}

/// A tool use's input and what it gave back.
fn exchange(entry: &Entry) -> (&str, &str) {
	match body(entry) {
		Body::Exchange { input, output } => (input, output),
		other => panic!("not an exchange: {other:?}"),
	}
}

fn words(record: &Record) -> Vec<&str> {
	entries(record).iter().map(|entry| entry.label.as_str()).collect()
}

fn item(text: &str, state: ItemState) -> Item {
	Item {
		text: text.into(),
		state,
	}
}

#[test]
fn a_record_opens_with_what_was_asked_and_works() {
	let mut record = record();
	let first = &entries(&record)[0];
	assert_eq!(
		(first.label.as_str(), first.status, first.outlined),
		("asked", Status::Done, false)
	);
	assert_eq!((text(first), first.title.as_str()), ("Say hi", "Say hi"));
	assert_eq!(record.transcript().head().progress, Progress::Working);
	assert_eq!(replayed(&record.take()), *record.transcript());
}

#[test]
fn one_table_names_every_label_with_its_form() {
	let forms: Vec<_> = Label::ALL.iter().map(|label| (label.word(), label.form())).collect();
	assert_eq!(
		forms,
		[
			("asked", label::Form::Text),
			("said", label::Form::Text),
			("thought", label::Form::Text),
			("read", label::Form::Exchange),
			("edit", label::Form::Diff),
			("search", label::Form::Exchange),
			("run", label::Form::Exchange),
			("fetch", label::Form::Exchange),
			("subagent", label::Form::Child),
			("task", label::Form::Exchange),
			("command", label::Form::Child),
			("tool", label::Form::Exchange),
			("plan", label::Form::List),
			("notice", label::Form::Text),
			("raw", label::Form::Data),
			("question", label::Form::Request),
			("approval", label::Form::Request),
		]
	);
	let words = Words::new().unwrap();
	for label in Label::ALL {
		assert_eq!(words.of(label).as_str(), label.word());
		assert_eq!(label.outlined(), label == Label::Said);
	}
}

#[test]
fn only_the_agents_own_prose_is_outlined() {
	let mut record = record();
	prose(&mut record, "I will look.", false, 1);
	act(&mut record, Act::Reasoning("hmm".into()), 2);
	record.step(Step::of(Act::Prose("sub".into())).within(Some("toolu_a")), false, 3);
	let outlined: Vec<_> = entries(&record)
		.iter()
		.map(|e| (e.label.as_str(), e.outlined))
		.collect();
	assert_eq!(
		outlined,
		[("asked", false), ("said", true), ("thought", false), ("said", false)]
	);
}

#[test]
fn streamed_prose_grows_one_entry_and_joins_its_appends() {
	let mut record = record();
	record.take();
	for (at, piece) in [(1, "He"), (2, "llo, "), (3, "wor"), (4, "ld")] {
		record.step(Step::of(Act::Prose(piece.into())), true, at);
	}
	assert_eq!(words(&record), ["asked", "said"]);
	assert_eq!(
		(text(last(&record)), last(&record).status),
		("Hello, world", Status::Active)
	);
	let changes = record.take();
	assert!(
		matches!(&changes[..], [Out::Own(Change::Open(_)), Out::Own(Change::Append { text, .. })] if text == "llo, world"),
		"{changes:?}"
	);
	record.step(Step::of(Act::Reasoning("x".into())), true, 5);
	assert_eq!(entries(&record)[1].status, Status::Done);
	assert_eq!(entries(&record)[1].title, "Hello, world");
}

#[test]
fn a_streamed_title_follows_the_first_line_once_it_ends() {
	let mut record = record();
	for piece in ["Reading the", " file now.\nThen", " more"] {
		record.step(Step::of(Act::Prose(piece.into())), true, 1);
	}
	assert_eq!(last(&record).title, "Reading the file now.");
	assert_eq!(text(last(&record)), "Reading the file now.\nThen more");
}

#[test]
fn a_whole_message_opens_its_own_entry_already_done() {
	let mut record = record();
	prose(&mut record, "One", false, 1);
	record.take();
	prose(&mut record, "Two\nmore", false, 2);
	assert!(matches!(&record.take()[..], [Out::Own(Change::Open(_))]));
	let said: Vec<_> = entries(&record)[1..]
		.iter()
		.map(|e| (text(e), e.title.as_str(), e.status, e.ended))
		.collect();
	assert_eq!(
		said,
		[
			("One", "One", Status::Done, Some(1)),
			("Two\nmore", "Two", Status::Done, Some(2))
		]
	);
}

#[test]
fn a_different_step_ends_prose_as_done_and_new_prose_opens_a_new_entry() {
	let mut record = record();
	prose(&mut record, "First", true, 5);
	act(&mut record, begin("k", run("ls")), 6);
	assert_eq!(
		(entries(&record)[1].status, entries(&record)[1].ended),
		(Status::Done, Some(6))
	);
	act(&mut record, end("k", false, ""), 7);
	prose(&mut record, "Second", false, 8);
	assert_eq!(words(&record), ["asked", "said", "run", "said"]);
}

#[test]
fn prose_of_another_kind_or_agent_does_not_grow_the_entry() {
	let mut record = record();
	prose(&mut record, "a", true, 1);
	act(&mut record, Act::Reasoning("b".into()), 2);
	record.step(Step::of(Act::Prose("c".into())).within(Some("t")), true, 3);
	record.step(Step::of(Act::Prose("d".into())).within(Some("t")), true, 4);
	record.step(Step::of(Act::Prose("e".into())).within(Some("u")), true, 5);
	let shown: Vec<_> = entries(&record).iter().map(|e| (e.label.as_str(), text(e))).collect();
	assert_eq!(
		shown,
		[
			("asked", "Say hi"),
			("said", "a"),
			("thought", "b"),
			("said", "cd"),
			("said", "e")
		]
	);
}

#[test]
fn prose_the_kind_cannot_hold_in_one_body_continues_in_a_new_entry() {
	let mut record = record();
	let piece = "x".repeat(MAX_BODY_BYTES / 2 + 1);
	for text in [piece.as_str(), piece.as_str(), "tail"] {
		record.step(Step::of(Act::Prose(text.into())), true, 1);
	}
	let said: Vec<_> = entries(&record).iter().filter(|e| e.label.as_str() == "said").collect();
	assert_eq!(said.len(), 2);
	assert_eq!(
		(text(said[0]), text(said[1])),
		(piece.as_str(), format!("{piece}tail").as_str())
	);
	assert!(said[0].status.settled() && !said[1].status.settled());
	assert!(said.iter().all(|entry| entry.outlined));
}

#[test]
fn a_whole_message_past_one_body_continues_in_entries_that_are_all_done() {
	let mut record = record();
	let whole = format!("{}{}", "a".repeat(MAX_BODY_BYTES), "b".repeat(100));
	prose(&mut record, &whole, false, 1);
	let said: Vec<_> = entries(&record).iter().filter(|e| e.label.as_str() == "said").collect();
	assert_eq!(said.len(), 2);
	assert_eq!(format!("{}{}", text(said[0]), text(said[1])), whole);
	assert!(said.iter().all(|entry| entry.status == Status::Done));
}
