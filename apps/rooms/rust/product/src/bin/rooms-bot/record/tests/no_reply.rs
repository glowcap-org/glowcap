//! The no-reply mark is a notice and never a said entry, however it streams.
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

/// The mark after nothing but space is a notice alone, whether it comes in
/// one piece or several and however much space comes first, and a second
/// decline adds no notice.
#[test]
fn a_mark_after_only_space_becomes_one_notice() {
	let whole = format!("  {NO_REPLY}\n");
	let space = " \n".repeat(2 * NO_REPLY.len());
	let long = format!("{space}{NO_REPLY}\n");
	let cases = [
		vec![whole.as_str()],
		vec!["\n\n[[no", " reply]]"],
		vec![long.as_str()],
		vec![space.as_str(), "[[no", " reply]]"],
	];
	for pieces in cases {
		let mut record = record();
		for piece in pieces {
			prose(&mut record, piece, 1);
		}
		assert!(said(&record).is_empty());
		record.release_held(2);
		assert_eq!(notices(&record), 1);
		record.declined(3);
		assert_eq!(notices(&record), 1);
	}
}

#[test]
fn a_streamed_mark_waits_unopened_and_then_is_a_notice() {
	let mut record = record();
	let before = entries(&record).len();
	for piece in ["[[no", " rep", "ly]]", "\n"] {
		prose(&mut record, piece, 1);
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
		prose(&mut record, piece, 1);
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
	prose(&mut record, "[[no", 1);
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
fn a_stream_that_ends_with_the_mark_keeps_what_it_says_before_and_never_shows_the_mark() {
	let mut record = record();
	for piece in ["Nobody ", "asked me.\n\n[", "[no", " reply]", "]", "\n"] {
		prose(&mut record, piece, 1);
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
		prose(&mut record, piece, 1);
	}
	record.close(Ending::Done, 2);
	assert_eq!(said_bodies(&record), ["It says [[no reply]] when done [[no"]);
	assert_eq!(notices(&record), 0);
}
