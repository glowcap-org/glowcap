//! Steering fetches across the ends of runs: a fetch whose run ended beside
//! one for the next run.
use super::*;

/// Line `seq` from `ann`, saying `text`, with one file.
fn filed(seq: u64, text: &str) -> Queued {
	let mut filed = said(seq, Some("ann"), text);
	filed.trigger.files = vec![crate::bot::rooms::Attachment {
		token: "t".into(),
		index: 0,
		name: "a".into(),
		mime: "text/plain".into(),
		size: 1,
		width: 0,
		height: 0,
	}];
	filed
}

/// A line's fetch outlives its run, the line's waiting turn starts as the
/// next run, and a line read then waits for its own fetch for that run, so
/// two fetches are out at once. Each line is held once, and only the live
/// fetch tells its run anything.
#[test]
fn a_fetch_whose_run_ended_beside_one_for_the_next_run_holds_each_line_once() {
	let mut at = working("bot-intake-files-stale");
	let (open, _) = at.steers.open(&at.room, at.id, None);
	at.lanes.queue(&at.room, filed(2, "@bot this one"));
	let stale = only(held!(at).unwrap());
	drop(open);
	at.ledger.done(&at.store, at.id).unwrap();
	at.lanes.release(&at.room);
	assert_eq!(at.lanes.next(), Some((at.room.clone(), stale.waiting)));
	at.lanes.started(&at.room);
	at.ledger.start_run(&at.store, stale.waiting, 0).unwrap();
	let (_open, mut heard) = at.steers.open(&at.room, stale.waiting, None);
	at.lanes.queue(&at.room, filed(3, "@bot and this"));
	let live = only(held!(at).unwrap());
	assert_eq!(live.turn, stale.waiting);
	for fetch in [landed(&live, saved()), landed(&stale, saved())] {
		join(&mut at.lanes, &mut at.ledger, &at.store, &at.steers, fetch).unwrap();
	}
	let told = heard.try_recv().unwrap();
	assert!(told.contains("@bot and this"), "{told}");
	assert!(heard.try_recv().is_err(), "the run was told a line twice");
	assert_eq!(triggers(&at.ledger, stale.waiting), [2, 3]);
	assert_eq!(at.ledger.open(), [stale.waiting]);
	assert_eq!(at.lanes.first_unstarted(&at.room), None);
}
