//! A command the turn leaves running opens under the transcript at a number
//! the record gives once, and an entry of the record links it.
use super::*;

#[test]
fn numbers_under_a_transcript_are_given_once_and_never_the_stops() {
	let mut record = record();
	let first = record.reserve().unwrap();
	assert_ne!(first, STOP);
	assert_eq!(record.reserve(), Some(Held(first.0 + 1)));
	record.under = Held(u32::MAX - 1);
	assert_eq!(record.reserve(), Some(Held(u32::MAX - 1)));
	assert_eq!(record.reserve(), None);
	assert_eq!(record.reserve(), None);
}

#[test]
fn a_command_is_an_entry_that_links_its_terminal() {
	let mut record = record();
	act(&mut record, Act::Prose("Starting the build.".into()), 5);
	let number = record.reserve().unwrap();
	assert!(record.command("watch", number, 9));
	let entry = record.transcript().entries().last().unwrap().clone();
	assert_eq!((entry.label.as_str(), entry.title.as_str()), ("command", "watch"));
	assert_eq!((entry.status, entry.began, entry.ended), (Status::Done, 9, Some(9)));
	let linked = Linked {
		kind: Word::new(terminal::KIND).unwrap(),
		reference: number,
	};
	assert_eq!(entry.content, Content::Body(Body::Child(linked)));
	// The prose before it ended when the command's entry opened.
	let said = &record.transcript().entries()[1];
	assert_eq!((said.label.as_str(), said.status), ("said", Status::Done));
	assert_eq!(replayed(&record.take()), *record.transcript());
}

#[test]
fn a_closed_record_links_no_command() {
	let mut record = record();
	record.close(Ending::Done, 1);
	let number = record.reserve().unwrap();
	let before = record.transcript().clone();
	assert!(!record.command("watch", number, 2));
	assert_eq!(*record.transcript(), before);
	assert_eq!(record.unplaced().after_close, 1);
}
