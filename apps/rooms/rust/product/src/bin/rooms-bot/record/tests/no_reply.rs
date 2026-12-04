//! The no-reply mark is a notice and never a said entry, whole or streamed.
use super::*;
use crate::bot::reply::NO_REPLY;

fn said(record: &Record) -> Vec<String> {
	entries(record)
		.iter()
		.filter(|entry| entry.label.as_str() == "said")
		.map(|entry| entry.title.clone())
		.collect()
}

fn notices(record: &Record) -> usize {
	entries(record)
		.iter()
		.filter(|entry| entry.title == text::declined())
		.count()
}

#[test]
fn a_whole_message_that_is_the_mark_becomes_one_notice() {
	let mut record = record();
	prose(&mut record, &format!("  {NO_REPLY}\n"), false, 1);
	assert!(said(&record).is_empty());
	assert_eq!(notices(&record), 1);
	record.declined(2);
	assert_eq!(notices(&record), 1);
}

#[test]
fn a_whole_message_that_only_starts_like_the_mark_stays_prose() {
	let mut record = record();
	prose(&mut record, &format!("{NO_REPLY} but"), false, 1);
	assert_eq!(said(&record).len(), 1);
	assert_eq!(notices(&record), 0);
}

#[test]
fn a_streamed_mark_waits_unopened_and_then_is_a_notice() {
	let mut record = record();
	let before = entries(&record).len();
	for piece in ["[[no", " rep", "ly]]", "\n"] {
		prose(&mut record, piece, true, 1);
		assert_eq!(entries(&record).len(), before);
	}
	record.close(Ending::Done, 2);
	assert!(said(&record).is_empty());
	assert_eq!(notices(&record), 1);
	assert_eq!(replayed(&record.take()), *record.transcript());
}

#[test]
fn a_stream_that_starts_like_the_mark_and_is_not_keeps_every_byte() {
	let mut record = record();
	for piece in ["[[no", " rep", "ort]] done"] {
		prose(&mut record, piece, true, 1);
	}
	record.close(Ending::Done, 2);
	let entry = entries(&record)
		.iter()
		.find(|entry| entry.label.as_str() == "said")
		.unwrap();
	assert_eq!(body(entry), &Body::Text("[[no report]] done".into()));
	assert_eq!(notices(&record), 0);
}

#[test]
fn a_streamed_prefix_of_the_mark_that_ends_the_turn_is_prose() {
	let mut record = record();
	prose(&mut record, "[[no", true, 1);
	act(&mut record, begin("a", run("ls")), 2);
	let first = entries(&record)
		.iter()
		.find(|entry| entry.label.as_str() == "said")
		.unwrap();
	assert_eq!(body(first), &Body::Text("[[no".into()));
}

fn said_bodies(record: &Record) -> Vec<String> {
	entries(record)
		.iter()
		.filter(|entry| entry.label.as_str() == "said")
		.map(|entry| match body(entry) {
			Body::Text(text) => text.clone(),
			other => panic!("a said entry holds {other:?}"),
		})
		.collect()
}

#[test]
fn a_whole_message_that_ends_with_the_mark_keeps_what_it_says_before_and_adds_one_notice() {
	let mut record = record();
	prose(&mut record, &format!("Nobody asked me.\n\n{NO_REPLY}\n"), false, 1);
	assert_eq!(said_bodies(&record), ["Nobody asked me."]);
	assert_eq!(notices(&record), 1);
}

#[test]
fn a_stream_that_ends_with_the_mark_keeps_what_it_says_before_and_never_shows_the_mark() {
	let mut record = record();
	for piece in ["Nobody ", "asked me.\n\n[", "[no", " reply]", "]", "\n"] {
		prose(&mut record, piece, true, 1);
		assert!(
			said_bodies(&record).iter().all(|body| !body.contains("[[")),
			"{piece:?}"
		);
	}
	record.close(Ending::Done, 2);
	assert_eq!(said_bodies(&record), ["Nobody asked me.\n\n"]);
	assert_eq!(notices(&record), 1);
	assert_eq!(replayed(&record.take()), *record.transcript());
}

#[test]
fn a_stream_that_quotes_the_mark_before_more_text_keeps_every_byte() {
	let mut record = record();
	for piece in ["It says ", "[[no reply]", "]", " when done", " [", "[no"] {
		prose(&mut record, piece, true, 1);
	}
	record.close(Ending::Done, 2);
	assert_eq!(said_bodies(&record), ["It says [[no reply]] when done [[no"]);
	assert_eq!(notices(&record), 0);
}
