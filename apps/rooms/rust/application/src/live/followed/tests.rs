//! A copy reached only through bytes, with a terminal as the kind.
use super::*;
use crate::live::{
	Snapshot, Step, fixtures,
	terminal::{Change, Status, Terminal},
	wire::{PAGE_BYTES, pages},
};

fn reading() -> Reading<&'static str> {
	Reading::new(&Kind::of::<Terminal>())
}
/// Hand a reading one send, with `beside` next to its last page.
fn send(reading: &mut Reading<&'static str>, sent: &Sent<Terminal>, beside: &[&'static str]) -> Result<bool, Retired> {
	let bytes = sent.encode().unwrap();
	let mut moved = false;
	for (page, last) in pages(&bytes) {
		let beside = if last { beside.to_vec() } else { Vec::new() };
		moved = reading.take(Ok::<_, String>(Told::Send { page, last, beside }))? == Took::Moved;
	}
	Ok(moved)
}
fn snapshot(revision: u64) -> Sent<Terminal> {
	let state = fixtures::terminal(4);
	Sent::Snapshot(Snapshot { revision, state })
}
fn step(revision: u64, change: Change) -> Sent<Terminal> {
	let changes = vec![change];
	Sent::Step(Step { revision, changes })
}
fn wrote(revision: u64) -> Sent<Terminal> {
	step(revision, Change::Write(b"ok\n".to_vec()))
}
fn held(reading: &Reading<&'static str>) -> Option<Terminal> {
	let state = reading.copy().state()?;
	Some(serde_json::from_slice(&state).unwrap())
}

#[test]
fn a_reading_applies_its_sends_and_keeps_its_copy_when_its_sends_stop() {
	let mut reading = reading();
	assert!(reading.copy().revision().is_none() && held(&reading).is_none());
	assert_eq!(send(&mut reading, &snapshot(0), &["operate"]), Ok(true));
	assert_eq!(send(&mut reading, &wrote(1), &[]), Ok(true));
	// Half a send arrives, and then the host says the follow is over.
	let page = [b'x'; PAGE_BYTES];
	let half = Told::Send {
		page: &page,
		last: false,
		beside: Vec::new(),
	};
	assert_eq!(reading.take(Ok::<_, String>(half)), Ok(Took::Page));
	let over = Told::Ended { why: "withdrawn" };
	assert_eq!(reading.take(Ok::<_, String>(over)), Ok(Took::Ended("withdrawn")));
	assert!(!reading.copy().closed());
	assert_eq!(held(&reading).unwrap().bytes(), b"ok\n");
	// The half went with the stop, so a send that comes later starts whole.
	assert_eq!(send(&mut reading, &snapshot(2), &["operate"]), Ok(true));
	assert_eq!(reading.copy().revision(), Some(2));
}

#[test]
fn a_send_its_kind_refuses_retires_the_reading_with_no_copy() {
	let mut first = reading();
	assert_eq!(send(&mut first, &wrote(1), &[]), Err(Retired::First));
	assert!(first.copy().revision().is_none());

	let mut stale = reading();
	send(&mut stale, &snapshot(0), &["operate"]).unwrap();
	send(&mut stale, &wrote(1), &[]).unwrap();
	assert!(matches!(send(&mut stale, &wrote(1), &[]), Err(Retired::Kind(_))));
	assert!(held(&stale).is_none());
	assert_eq!(
		stale.binding(Held(4), Role::Control).map(|(_, reference)| reference),
		None
	);

	// A send names each reference beside it, and one that came with too
	// few or too many is refused.
	let mut short = reading();
	assert_eq!(
		send(&mut short, &snapshot(0), &[]),
		Err(Retired::Send(Invalid::References))
	);
	let mut torn = reading();
	let page = Told::Send {
		page: &[],
		last: false,
		beside: Vec::new(),
	};
	assert_eq!(torn.take(Ok::<_, String>(page)), Err(Retired::Send(Invalid::Page)));
}

#[test]
fn a_reading_holds_one_reference_for_each_number_its_copy_names() {
	let mut reading = reading();
	send(&mut reading, &snapshot(0), &["first"]).unwrap();
	assert_eq!(
		(
			reading.binding(Held(4), Role::Control).map(|(_, reference)| reference),
			reading.binding(Held(5), Role::Control).map(|(_, reference)| reference)
		),
		(Some(&"first"), None)
	);
	// A fresh snapshot brings the reference again, and the later one is kept.
	send(&mut reading, &snapshot(1), &["again"]).unwrap();
	assert_eq!(
		reading.binding(Held(4), Role::Control).map(|(_, reference)| reference),
		Some(&"again")
	);
	// The command ended and its control went with it.
	send(&mut reading, &step(2, Change::End(Status::Exited(0))), &[]).unwrap();
	assert!(reading.copy().closed() && reading.copy().numbers().all().is_empty());
	assert_eq!(
		reading.binding(Held(4), Role::Control).map(|(_, reference)| reference),
		None
	);

	let mut retired = self::reading();
	send(&mut retired, &snapshot(0), &["first"]).unwrap();
	retired.retire();
	assert!(retired.copy().revision().is_none());
	assert_eq!(
		retired.binding(Held(4), Role::Control).map(|(_, reference)| reference),
		None
	);
}

#[test]
fn a_reading_takes_each_message_its_inbox_reads_and_retires_on_anything_else() {
	let mut reading = reading();
	let page = snapshot(3).encode().unwrap();
	let sent = Told::Send {
		page: &page,
		last: true,
		beside: vec!["operate"],
	};
	assert_eq!(reading.take(Ok::<_, String>(sent)), Ok(Took::Moved));
	assert_eq!(reading.copy().revision(), Some(3));

	let mut other = self::reading();
	send(&mut other, &snapshot(0), &["operate"]).unwrap();
	let refused = other.take(Err("a follower takes no such message"));
	assert_eq!(
		refused,
		Err(Retired::Message("a follower takes no such message".into()))
	);
	assert!(other.copy().revision().is_none());
	assert_eq!(
		other.binding(Held(4), Role::Control).map(|(_, reference)| reference),
		None
	);
}
