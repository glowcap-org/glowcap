//! Closing, and a host that does not keep up.
use super::*;

#[test]
fn closing_settles_every_open_entry_then_closes_and_a_later_step_is_counted() {
	let mut record = record();
	prose(&mut record, "working", true, 1);
	act(&mut record, begin("a", run("sleep")), 2);
	act(
		&mut record,
		Act::Plan {
			key: Some("p".into()),
			items: vec![item("x", ItemState::Active)],
		},
		3,
	);
	record.close(Ending::Failed, 9);
	let states: Vec<_> = entries(&record).iter().map(|e| (e.status, e.ended)).collect();
	assert_eq!(
		states,
		[
			(Status::Done, Some(0)),
			(Status::Done, Some(2)),
			(Status::Failed, Some(9)),
			(Status::Failed, Some(9))
		]
	);
	assert_eq!(record.transcript().head().progress, Progress::Closed(Ending::Failed));
	prose(&mut record, "late", false, 10);
	record.notice("late", 10);
	record.close(Ending::Done, 11);
	assert_eq!(record.unplaced().after_close, 2);
	assert_eq!(record.transcript().head().progress, Progress::Closed(Ending::Failed));
	assert_eq!(replayed(&record.take()), *record.transcript());
}

#[test]
fn a_turn_that_finished_closes_its_open_entries_done() {
	let mut record = record();
	act(&mut record, begin("a", run("sleep")), 2);
	record.close(Ending::Done, 5);
	assert_eq!(last(&record).status, Status::Done);
}

#[test]
fn a_host_that_does_not_take_changes_is_refused_steps_whole_and_close_still_lands() {
	let mut record = record();
	let big = "x".repeat(MAX_BODY_BYTES / 2);
	let mut at = 0;
	while record.unplaced().behind == 0 {
		at += 1;
		act(&mut record, begin(&format!("k{at}"), run(&big)), at);
		assert!(at < 1000, "never fell behind");
	}
	let frozen = record.transcript().clone();
	act(&mut record, begin("late", run("ls")), at + 1);
	prose(&mut record, "late", false, at + 2);
	assert_eq!(*record.transcript(), frozen);
	let behind = record.unplaced().behind;
	assert!(behind >= 3);
	record.close(Ending::Lost, at + 3);
	assert_eq!(text(last(&record)), format!("{behind} steps are not shown here."));
	assert_eq!(record.transcript().head().progress, Progress::Closed(Ending::Lost));
	assert!(entries(&record).iter().all(|e| e.status.settled()));
	let handed = record.take();
	assert_eq!(replayed(&handed), *record.transcript());
	assert!(matches!(
		handed.last(),
		Some(Out::Own(Change::Progress(Progress::Closed(Ending::Lost))))
	));
	act(&mut record, begin("again", run("ls")), at + 4);
	assert_eq!(record.unplaced().after_close, 1);
}

#[test]
fn taking_changes_lets_a_record_that_fell_behind_take_steps_again() {
	let mut record = record();
	let big = "x".repeat(MAX_BODY_BYTES / 2);
	for at in 0..40 {
		act(&mut record, begin(&format!("k{at}"), run(&big)), at);
	}
	assert!(record.unplaced().behind > 0);
	record.take();
	let behind = record.unplaced().behind;
	act(&mut record, begin("n", run("ls")), 99);
	assert_eq!((record.unplaced().behind, last(&record).title.as_str()), (behind, "ls"));
	let gap = &entries(&record)[entries(&record).len() - 2];
	assert_eq!((gap.label.as_str(), gap.began), ("notice", 99));
	act(&mut record, begin("m", run("pwd")), 100);
	assert_eq!(
		entries(&record).iter().filter(|e| e.label.as_str() == "notice").count(),
		1
	);
}

#[test]
fn a_change_the_kind_refuses_is_counted_and_never_queued() {
	let mut record = record();
	act(
		&mut record,
		begin(
			"a",
			Tool::Edit {
				path: "bad\npath".into(),
				edit: Edit::Patch { hunks: "+x\n".into() },
			},
		),
		1,
	);
	assert_eq!(last(&record).content, Content::Trimmed);
	assert_eq!(replayed(&record.take()), *record.transcript());
	let mut closed = Record::new(TITLE, PRODUCER, ("x", None), places(), Vec::new()).unwrap();
	closed.close(Ending::Done, 1);
	closed.take();
	closed.notice("n", 2);
	assert!(closed.take().is_empty());
}

#[test]
fn what_is_asked_is_taken_exactly_or_refused() {
	assert_eq!(
		Record::new("t\nitle", PRODUCER, ("x", None), places(), Vec::new()).err(),
		Some(Refusal::Text)
	);
	let record = Record::new(
		TITLE,
		PRODUCER,
		(&"q".repeat(MAX_BODY_BYTES + 1), None),
		places(),
		Vec::new(),
	)
	.unwrap();
	assert_eq!(entries(&record)[0].content, Content::Trimmed);
}

#[test]
fn the_queue_joins_only_more_text_for_the_entry_the_last_change_grows() {
	let append = |id, text: &str| {
		Out::Own(Change::Append {
			id: EntryId(id),
			text: text.into(),
		})
	};
	let mut pending = pending::Pending::default();
	for change in [append(1, "a"), append(1, "b"), append(2, "c"), append(1, "d")] {
		pending.push(change);
	}
	assert_eq!(pending.take(), [append(1, "ab"), append(2, "c"), append(1, "d")]);
	assert!(pending.take().is_empty() && !pending.full());
}
