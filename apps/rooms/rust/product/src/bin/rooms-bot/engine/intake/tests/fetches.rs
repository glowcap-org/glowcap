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

/// At a full ledger a steering line with files needs a waiting turn it has
/// no room for, so it stays unheld as any line that needs a turn does, and
/// admission writes nothing until a turn ends. Then the line is held with
/// its fetch.
#[test]
fn a_steering_line_with_files_waits_unheld_at_a_full_ledger() {
	let mut at = working("bot-intake-files-full");
	let (_open, _) = at.steers.open(&at.room, at.id, None);
	let mut others = Vec::new();
	for seq in 10.. {
		if !at.ledger.has_room() {
			break;
		}
		let asked = Asked {
			conversation: ConversationId::new(format!("o{seq}")),
			kind: Kind::Direct,
			triggers: vec![queued(seq).trigger],
		};
		others.push(at.ledger.begin(&at.store, asked).unwrap());
	}
	at.lanes.queue(&at.room, filed(2, "@bot this one"));
	let file = at.store.root().join(crate::bot::ledger::FILE);
	let before = std::fs::read(&file).unwrap();
	for _ in 0..2 {
		assert!(held!(at).unwrap().is_empty(), "a line was held at a full ledger");
		assert_eq!(at.lanes.waiting(), 1, "the line left its lane");
		assert_eq!(
			std::fs::read(&file).unwrap(),
			before,
			"admission wrote at a full ledger"
		);
	}
	at.ledger.done(&at.store, others[0]).unwrap();
	let wanted = only(held!(at).unwrap());
	assert_eq!((wanted.turn, wanted.trigger.seq), (at.id, Seq(2)));
	assert_eq!(triggers(&at.ledger, wanted.waiting), [2]);
	assert_eq!(at.lanes.waiting(), 0);
}

/// Files land for a run that still takes input, but its turn can take no
/// more lines: they are let go, and the line keeps its waiting turn.
#[test]
fn files_for_a_turn_that_cannot_take_the_line_are_let_go() {
	let mut at = working("bot-intake-files-refused");
	let (_open, mut heard) = at.steers.open(&at.room, at.id, None);
	at.lanes.queue(&at.room, filed(2, "@bot this one"));
	let wanted = only(held!(at).unwrap());
	at.ledger.retry(&at.store, at.id, "tried".into()).unwrap();
	join(
		&mut at.lanes,
		&mut at.ledger,
		&at.store,
		&at.steers,
		landed(&wanted, saved()),
	)
	.unwrap();
	assert!(heard.try_recv().is_err());
	assert!(
		!at.steers.keeps(&at.room, Seq(2)),
		"the refused line's files stayed kept"
	);
	assert_eq!(triggers(&at.ledger, at.id), [1]);
	assert_eq!(triggers(&at.ledger, wanted.waiting), [2]);
	assert_eq!(at.lanes.first_unstarted(&at.room), Some(wanted.waiting));
}

/// An older turn that has not started is at the lane's front, as a halted
/// turn is, so the line would jump it: it does not move, its files are let
/// go, and it runs as its own turn after the older one.
#[test]
fn a_line_behind_an_older_unstarted_turn_keeps_its_own() {
	let mut at = working("bot-intake-files-behind");
	let (_open, mut heard) = at.steers.open(&at.room, at.id, None);
	at.lanes.queue(&at.room, filed(2, "@bot this one"));
	let wanted = only(held!(at).unwrap());
	at.lanes.halted(&at.room, at.id);
	join(
		&mut at.lanes,
		&mut at.ledger,
		&at.store,
		&at.steers,
		landed(&wanted, saved()),
	)
	.unwrap();
	assert!(heard.try_recv().is_err());
	assert!(
		!at.steers.keeps(&at.room, Seq(2)),
		"the unmoved line's files stayed kept"
	);
	assert_eq!(triggers(&at.ledger, at.id), [1]);
	assert_eq!(triggers(&at.ledger, wanted.waiting), [2]);
	assert_eq!(at.lanes.next(), Some((at.room.clone(), at.id)));
	at.lanes.started(&at.room);
	at.ledger.done(&at.store, at.id).unwrap();
	at.lanes.release(&at.room);
	assert_eq!(at.lanes.next(), Some((at.room.clone(), wanted.waiting)));
}
