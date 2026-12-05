//! A record's head holds the control that stops its turn until nothing does.
use super::*;

#[test]
fn a_new_record_names_one_control_that_stops_its_turn() {
	let record = record();
	let stop = record.transcript().head().stop.clone().unwrap();
	assert_eq!((stop.word.as_str(), stop.reference), (OPERATE, STOP));
	assert!(record.stops(STOP));
	assert!(!record.stops(Held(STOP.0 + 1)));
}

#[test]
fn a_record_past_stopping_takes_the_control_away_once() {
	let mut record = record();
	record.take();
	record.past_stopping();
	assert!(!record.stops(STOP));
	let taken = record.take();
	assert_eq!(taken.len(), 1, "{taken:?}");
	record.past_stopping();
	assert!(record.take().is_empty());
	assert_eq!(record.transcript().head().stop, None);
}

#[test]
fn a_closed_record_stops_nothing() {
	let mut record = record();
	record.close(Ending::Stopped, 1);
	assert!(!record.stops(STOP));
	assert_eq!(replayed(&record.take()), *record.transcript());
}
