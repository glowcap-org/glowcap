use super::*;
use crate::bot::{
	classify::Trigger,
	rooms::{Base, Does, Kind},
};
use rooms_testing::scratch::Scratch;

pub(super) fn event(seq: u64) -> Cursor {
	Cursor::new(format!("e{seq:x}")).unwrap()
}

fn trigger(seq: u64) -> Trigger {
	Trigger {
		thread: Default::default(),
		opening_until: None,
		scope: None,
		seq: Seq(seq),
		event: event(seq),
		line: format!("l{seq}"),
		said: None,
		from: None,
		text: format!("line {seq}"),
		files: Vec::new(),
	}
}

pub(super) fn asked(seqs: &[u64]) -> Asked {
	Asked {
		conversation: ConversationId::new("c1"),
		kind: Kind::Direct,
		triggers: seqs.iter().map(|seq| trigger(*seq)).collect(),
	}
}

pub(super) fn part(operation: &str, text: &str) -> Part {
	Part {
		operation: operation.into(),
		text: text.into(),
	}
}

pub(super) fn fresh(label: &str) -> (Scratch, Store, Ledger) {
	let dir = Scratch::create(label);
	let store = Store::open(&dir).unwrap();
	let ledger = Ledger::start(&store, Cursor::start()).unwrap();
	(dir, store, ledger)
}

#[test]
fn a_turn_walks_from_running_through_each_line_to_done() {
	let (_dir, store, mut ledger) = fresh("bot-ledger");
	let id = ledger.begin(&store, asked(&[5, 6])).unwrap();
	ledger.start_run(&store, id, 0).unwrap();
	assert!(matches!(
		ledger.phase(id),
		Some(Phase::Running {
			runs: Runs {
				progress: Progress::InFlight,
				..
			},
			..
		})
	));
	ledger.retry(&store, id, "crashed".into()).unwrap();
	assert!(matches!(
		ledger.phase(id),
		Some(Phase::Running {
			runs: Runs {
				spent: 1,
				progress: Progress::Ready,
			},
			..
		})
	));
	ledger
		.answer(&store, id, Content::Answer, vec![part("a", "one"), part("b", "two")])
		.unwrap();
	let sent_at = |base| Attempt::Sent {
		base: Base(base),
		after: event(4),
		looks: 0,
	};
	ledger.attempt(&store, id, sent_at(3)).unwrap();
	assert!(
		ledger.attempt(&store, id, sent_at(4)).is_err(),
		"an operation keeps the base it was first sent at"
	);
	ledger
		.attempt(&store, id, Attempt::Committed { base: Base(3) })
		.unwrap();
	ledger.part_sent(&store, id, None).unwrap();
	let Some(Phase::Sending { sent, attempt, .. }) = ledger.phase(id) else {
		panic!("the turn is not sending");
	};
	assert_eq!((*sent, attempt), (1, &Attempt::Unsent));
	assert!(
		ledger.reissue(&store, id, "c".into()).is_err(),
		"a line got a new operation before it was sent"
	);
	ledger.attempt(&store, id, sent_at(5)).unwrap();
	ledger.reissue(&store, id, "c".into()).unwrap();
	ledger.part_sent(&store, id, None).unwrap();
	assert!(
		ledger.part_sent(&store, id, None).is_err(),
		"a reply sends no line past its last"
	);
	ledger.done(&store, id).unwrap();
	assert!(ledger.open().is_empty());
	assert!(ledger.covers(&event(5)) && ledger.covers(&event(6)) && !ledger.covers(&event(7)));
}

#[test]
fn a_line_settled_without_being_kept_is_never_sent_again() {
	let (_dir, store, mut ledger) = fresh("bot-ledger-releasing");
	let id = ledger.begin(&store, asked(&[1])).unwrap();
	ledger
		.answer(&store, id, Content::Answer, vec![part("a", "1"), part("b", "2")])
		.unwrap();
	let sent = Attempt::Sent {
		base: Base(2),
		after: event(1),
		looks: 0,
	};
	ledger.attempt(&store, id, sent.clone()).unwrap();
	ledger
		.attempt(&store, id, Attempt::Releasing { base: Base(2) })
		.unwrap();
	for back in [sent, Attempt::Committed { base: Base(2) }, Attempt::Unsent] {
		assert!(ledger.attempt(&store, id, back.clone()).is_err(), "{back:?}");
	}
	assert!(ledger.reissue(&store, id, "x".into()).is_err());
	assert!(ledger.fail_rest(&store, id, part("f", "failed")).is_err());
	let reloaded = Ledger::load(&store).unwrap().unwrap();
	assert_eq!(
		reloaded.phase(id).cloned(),
		ledger.phase(id).cloned(),
		"the owed release did not survive a restart"
	);
	ledger.part_sent(&store, id, None).unwrap();
}

#[test]
fn a_refused_line_is_replaced_by_one_failure_line_after_the_sent_ones() {
	let (_dir, store, mut ledger) = fresh("bot-ledger-refused");
	let id = ledger.begin(&store, asked(&[1])).unwrap();
	ledger
		.answer(
			&store,
			id,
			Content::Answer,
			vec![part("a", "1"), part("b", "2"), part("c", "3")],
		)
		.unwrap();
	ledger.part_sent(&store, id, None).unwrap();
	ledger.fail_rest(&store, id, part("f", "failed")).unwrap();
	let Some(Phase::Sending {
		parts, content, sent, ..
	}) = ledger.phase(id)
	else {
		panic!("the turn is not sending");
	};
	assert_eq!(*content, Content::Failure);
	assert_eq!(*sent, 1);
	assert_eq!(
		parts.iter().map(|p| p.operation.as_str()).collect::<Vec<_>>(),
		["a", "f"]
	);
}

#[test]
fn a_reload_keeps_every_phase_the_cursor_and_the_turn_numbers() {
	let (_dir, store, mut ledger) = fresh("bot-ledger-reload");
	let running = ledger.begin(&store, asked(&[3])).unwrap();
	let sending = ledger.begin(&store, asked(&[8])).unwrap();
	ledger.start_run(&store, running, 1).unwrap();
	ledger
		.answer(&store, sending, Content::Answer, vec![part("op", "text")])
		.unwrap();
	ledger.advance(&store, &event(2), Seq(3)).unwrap();
	let again = Ledger::load(&store).unwrap().unwrap();
	assert_eq!((again.cursor(), again.cursor_seq()), (&event(2), Seq(3)));
	assert_eq!(again.phase(running), ledger.phase(running));
	assert_eq!(again.phase(sending), ledger.phase(sending));
	let raw = std::fs::read_to_string(store.root().join("turns.json")).unwrap();
	assert!(raw.contains(r#""phase":"sending""#) && !raw.contains('\n'), "{raw}");
	let mut again = again;
	assert!(
		again.begin(&store, asked(&[9])).unwrap() > sending,
		"a reload reused a turn number"
	);
}

#[test]
fn a_damaged_ledger_is_refused_by_name() {
	let (_dir, store, _ledger) = fresh("bot-ledger-damaged");
	std::fs::write(store.root().join("turns.json"), "{").unwrap();
	assert!(matches!(Ledger::load(&store), Err(Error::Unreadable { .. })));
	std::fs::write(
		store.root().join("turns.json"),
		r#"{"cursor":"","cursor_seq":0,"next_turn":1,"turns":[{"id":4,"phase":"done","covered":{"events":[],"last":0}}]}"#,
	)
	.unwrap();
	assert!(matches!(Ledger::load(&store), Err(Error::Unreadable { .. })));
	std::fs::remove_file(store.root().join("turns.json")).unwrap();
	assert!(Ledger::load(&store).unwrap().is_none());
}

#[test]
fn a_write_that_never_landed_leaves_memory_as_the_file_holds_it() {
	let (_dir, store, mut ledger) = fresh("bot-ledger-unchanged");
	let displaced = crate::bot::store::Displaced::new(store.root());
	let refused = ledger.begin(&store, asked(&[1]));
	displaced.restore();
	assert!(matches!(refused, Err(Error::Storage(_))), "{refused:?}");
	assert!(ledger.open().is_empty() && !ledger.covers(&event(1)));
	assert_eq!(ledger.begin(&store, asked(&[1])).unwrap(), TurnId(0));
}

#[test]
fn a_write_that_may_have_landed_is_written_again_before_anything_else() {
	let (_dir, store, mut ledger) = fresh("bot-ledger-unsettled");
	let file = store.root().join("turns.json");
	// A directory where the file goes makes the rename itself fail, after
	// which the file may hold either document.
	std::fs::remove_file(&file).unwrap();
	std::fs::create_dir_all(file.join("block")).unwrap();
	assert_eq!(
		ledger.begin(&store, asked(&[1])).unwrap(),
		TurnId(0),
		"the caller holds the turn memory holds"
	);
	assert!(
		ledger.covers(&event(1)),
		"memory holds the document that may be on disk"
	);
	assert!(
		matches!(ledger.durable(&store), Err(Error::Unsettled(_))),
		"the file still cannot be replaced"
	);
	assert!(
		matches!(ledger.begin(&store, asked(&[2])), Err(Error::Unsettled(_))),
		"no change is made while the last one is unwritten"
	);
	assert!(!ledger.covers(&event(2)));
	std::fs::remove_dir_all(&file).unwrap();
	assert_eq!(ledger.begin(&store, asked(&[2])).unwrap(), TurnId(1));
	let read = Ledger::load(&store).unwrap().unwrap();
	assert!(
		read.covers(&event(1)) && read.covers(&event(2)),
		"the next change wrote the unsettled one again first"
	);
	assert_eq!(read.open(), [TurnId(0), TurnId(1)]);
}

#[test]
fn a_run_whose_start_cannot_be_made_durable_spends_nothing() {
	let (_dir, store, mut ledger) = fresh("bot-ledger-start-run");
	let id = ledger.begin(&store, asked(&[1])).unwrap();
	let file = store.root().join("turns.json");
	std::fs::remove_file(&file).unwrap();
	std::fs::create_dir_all(file.join("block")).unwrap();
	assert!(matches!(ledger.start_run(&store, id, 0), Err(Error::Unsettled(_))));
	assert!(
		matches!(
			ledger.phase(id),
			Some(Phase::Running {
				runs: Runs {
					progress: Progress::Ready,
					..
				},
				..
			})
		),
		"a run the harness never began is in memory as started"
	);
	std::fs::remove_dir_all(&file).unwrap();
	ledger.start_run(&store, id, 0).unwrap();
	let read = Ledger::load(&store).unwrap().unwrap();
	assert!(matches!(
		read.phase(id),
		Some(Phase::Running {
			runs: Runs {
				spent: 0,
				progress: Progress::InFlight,
			},
			..
		})
	));
}

#[test]
fn a_finished_turn_fences_its_replay_until_the_cursor_number_passes_it() {
	let (_dir, store, mut ledger) = fresh("bot-ledger-fence");
	let early = ledger.begin(&store, asked(&[2])).unwrap();
	let late = ledger.begin(&store, asked(&[9])).unwrap();
	assert_eq!(ledger.finished(), 0);
	ledger.done(&store, early).unwrap();
	assert_eq!(ledger.finished(), 1);
	ledger.done(&store, late).unwrap();
	assert!(ledger.advance(&store, &event(5), Seq(5)).unwrap());
	assert_eq!(ledger.finished(), 2, "a dropped row is still a finished turn");
	assert!(
		ledger.phase(early).is_none(),
		"a finished turn behind the cursor is dropped"
	);
	assert!(
		ledger.covers(&event(9)),
		"a finished turn ahead of it still fences its replay"
	);
	assert!(
		!ledger.advance(&store, &event(4), Seq(5)).unwrap(),
		"the cursor never moves back"
	);
	assert_eq!(ledger.cursor(), &event(5));
	assert!(ledger.advance(&store, &event(9), Seq(10)).unwrap());
	assert!(ledger.phase(late).is_none());
}

#[test]
fn an_open_turn_is_never_dropped_by_the_cursor() {
	let (_dir, store, mut ledger) = fresh("bot-ledger-open");
	let id = ledger.begin(&store, asked(&[1])).unwrap();
	ledger.advance(&store, &event(50), Seq(50)).unwrap();
	assert!(ledger.phase(id).is_some());
}

#[test]
fn turns_wait_once_the_open_or_row_bounds_are_reached_and_a_cursor_move_frees_rows() {
	let (_dir, store, mut ledger) = fresh("bot-ledger-bounds");
	let too_many: Vec<u64> = (0..=MAX_TRIGGERS as u64).collect();
	assert!(ledger.begin(&store, asked(&too_many)).is_err());
	for open in 0..MAX_OPEN as u64 {
		assert!(ledger.has_room());
		ledger.begin(&store, asked(&[open])).unwrap();
	}
	assert!(!ledger.has_room(), "a turn past the open bound fits");
	assert!(ledger.begin(&store, asked(&[99])).is_err());
	for id in ledger.open() {
		ledger.done(&store, id).unwrap();
	}
	for seq in 100..100 + MAX_OPEN as u64 {
		ledger.begin(&store, asked(&[seq])).unwrap();
	}
	let first_new = ledger.open()[0];
	ledger.done(&store, first_new).unwrap();
	assert!(
		!ledger.has_room(),
		"finished rows the cursor has not passed still count"
	);
	ledger.advance(&store, &event(99), Seq(99)).unwrap();
	assert!(ledger.has_room(), "the cursor move did not drop the rows it passed");
}

#[test]
fn a_turn_takes_later_triggers_only_until_its_harness_starts() {
	let (_dir, store, mut ledger) = fresh("bot-ledger-extend");
	let id = ledger.begin(&store, asked(&[1])).unwrap();
	assert_eq!(ledger.room_in(id), MAX_TRIGGERS - 1);
	ledger.extend(&store, id, asked(&[2, 3]).triggers).unwrap();
	assert!(ledger.covers(&event(3)));
	let past: Vec<u64> = (10..10 + MAX_TRIGGERS as u64).collect();
	assert!(ledger.extend(&store, id, asked(&past).triggers).is_err());
	ledger.start_run(&store, id, 0).unwrap();
	assert_eq!(ledger.room_in(id), 0);
	assert!(ledger.extend(&store, id, asked(&[4]).triggers).is_err());
	assert!(!ledger.covers(&event(4)));
}

/// A turn with `count` lines, each sent and committed at base 1.
pub(super) fn sending(store: &Store, ledger: &mut Ledger, count: usize) -> TurnId {
	let id = ledger.begin(store, asked(&[1])).unwrap();
	let parts = (0..count).map(|line| part(&format!("op{line}"), "text")).collect();
	ledger.answer(store, id, Content::Answer, parts).unwrap();
	id
}

pub(super) fn replaced(operation: &str) -> Replaced {
	Replaced {
		operation: operation.into(),
		base: Base(1),
		conversation: ConversationId::new("c1"),
		text: "text".into(),
		does: Does::plain(),
	}
}

#[test]
fn a_line_finished_by_its_echo_is_settled_and_recorded_in_one_write_and_dropped_when_asked() {
	let (_dir, store, mut ledger) = fresh("bot-ledger-replaced");
	let id = sending(&store, &mut ledger, 2);
	assert_eq!(ledger.part_replaced(&store, id, replaced("op0")).unwrap(), None);
	let Some(Phase::Sending { sent, .. }) = ledger.phase(id) else {
		panic!("the turn is not sending");
	};
	assert_eq!((*sent, ledger.replaced()), (1, &[replaced("op0")][..]));
	let loaded = Ledger::load(&store).unwrap().unwrap();
	assert_eq!(loaded.replaced(), ledger.replaced(), "the record is in the file");
	assert!(loaded.sent().is_empty(), "a settled line is no line to ask about");
	ledger
		.drop_replaced(&store, &BTreeSet::from(["other".to_owned()]))
		.unwrap();
	assert_eq!(ledger.replaced().len(), 1, "a record nobody named stays");
	ledger
		.drop_replaced(&store, &BTreeSet::from(["op0".to_owned()]))
		.unwrap();
	assert!(ledger.replaced().is_empty());
	assert!(Ledger::load(&store).unwrap().unwrap().replaced().is_empty());
}

#[test]
fn a_record_past_the_bound_drops_the_oldest_and_returns_it() {
	let (_dir, store, mut ledger) = fresh("bot-ledger-replaced-bound");
	let id = sending(&store, &mut ledger, MAX_REPLACED + 1);
	for line in 0..MAX_REPLACED {
		assert_eq!(
			ledger
				.part_replaced(&store, id, replaced(&format!("op{line}")))
				.unwrap(),
			None
		);
	}
	let dropped = ledger
		.part_replaced(&store, id, replaced(&format!("op{MAX_REPLACED}")))
		.unwrap();
	assert_eq!(dropped, Some(replaced("op0")));
	assert_eq!(ledger.replaced().len(), MAX_REPLACED);
	assert_eq!(ledger.replaced()[0], replaced("op1"));
}

#[test]
fn a_ledger_holding_more_records_than_the_session_has_places_or_one_twice_is_unreadable() {
	let (_dir, store, mut ledger) = fresh("bot-ledger-replaced-unreadable");
	ledger.replaced = (0..=MAX_REPLACED).map(|line| replaced(&format!("op{line}"))).collect();
	ledger.persist(&store).unwrap();
	assert!(matches!(Ledger::load(&store), Err(Error::Unreadable { .. })));
	ledger.replaced = vec![replaced("op0"), replaced("op0")];
	ledger.persist(&store).unwrap();
	assert!(matches!(Ledger::load(&store), Err(Error::Unreadable { .. })));
}

#[test]
fn a_ledger_past_its_bound_is_a_typed_refusal_before_any_write() {
	let (_dir, store, mut ledger) = fresh("bot-ledger-too-large");
	let mut huge = asked(&[1]);
	huge.triggers[0].text = "x".repeat(MAX_LEDGER_BYTES);
	let before = std::fs::read(store.root().join("turns.json")).unwrap();
	assert!(matches!(ledger.begin(&store, huge), Err(Error::TooLarge { .. })));
	assert_eq!(std::fs::read(store.root().join("turns.json")).unwrap(), before);
	assert!(ledger.open().is_empty());
}

/// The process test of a crowd of conversations (`tests/bot_process/turns.rs`)
/// cannot import the bound, so it must name the rows the ledger holds.
#[test]
fn the_crowd_process_test_names_the_rows_the_ledger_holds() {
	let test = include_str!("../../../../tests/bot_process/turns.rs");
	assert!(
		test.contains(&format!("const ROWS: u64 = {MAX_ROWS};")),
		"turns.rs names another row count than MAX_ROWS ({MAX_ROWS})"
	);
}

#[test]
fn a_scheduled_occurrence_survives_lost_acknowledgement_and_never_covers_a_message() {
	let (_scratch, store, mut ledger) = fresh("check-in-admission");
	let scope: crate::bot::rooms::Scope = serde_json::from_value(serde_json::json!({
		"grant":"test-grant", "target":"test-route", "kind":"room","conversation":"c1"
	}))
	.unwrap();
	let scheduled = |op: &str| Scheduled {
		scope: scope.clone(),
		operation: op.into(),
		task: "Review progress".into(),
	};
	let request = BTreeSet::from(["first".to_owned()]);
	let first = ledger.begin_scheduled(&store, scheduled("first"), &request).unwrap();
	assert_eq!(ledger.asked(first), rooms_application::agents::thread::Asked::Schedule);
	assert_eq!(ledger.room_in(first), 0);
	assert!(!ledger.covers(&event(1)));
	assert!(Ledger::scheduled_turn_in(store.root(), first, "another").is_err());
	assert_eq!(
		Ledger::scheduled_turn_in(store.root(), first, "c1").unwrap(),
		Some(scope.clone())
	);
	let mut ledger = Ledger::load(&store).unwrap().unwrap();
	assert!(ledger.admitted("first"));
	assert!(ledger.begin_scheduled(&store, scheduled("first"), &request).is_err());
	ledger.done(&store, first).unwrap();
	assert!(ledger.advance(&store, &Cursor::start(), Seq(0)).unwrap());
	let persisted = std::fs::read_to_string(store.root().join(FILE)).unwrap();
	assert!(!persisted.contains("Review progress") && !persisted.contains("test-route"));
	assert!(Ledger::scheduled_turn_in(store.root(), first, "c1").is_err());
	let mut ledger = Ledger::load(&store).unwrap().unwrap();
	assert!(ledger.phase(first).is_none() && ledger.admitted("first"));
	// A later occurrence, after the clock saved the first acknowledgement,
	// prunes the first dedup record even in a conversation with no traffic.
	let second = ledger
		.begin_scheduled(&store, scheduled("second"), &BTreeSet::from(["second".into()]))
		.unwrap();
	assert_ne!(first, second);
	assert!(!ledger.admitted("first"));
	let incoming = ledger.begin(&store, asked(&[1])).unwrap();
	assert_eq!(Ledger::scheduled_turn_in(store.root(), incoming, "c1").unwrap(), None);
	assert_eq!(ledger.cursor_seq(), Seq(0));
}

#[test]
fn a_called_off_turn_admits_no_further_action() {
	let (_scratch, store, mut ledger) = fresh("called-off-admission");
	let incoming = ledger.begin(&store, asked(&[1])).unwrap();
	assert_eq!(Ledger::scheduled_turn_in(store.root(), incoming, "c1").unwrap(), None);
	assert!(ledger.call_off(&store, incoming).unwrap());
	let Err(Error::Declined(declined)) = Ledger::turn_scopes_in(store.root(), incoming, "c1") else {
		panic!("a called-off turn admitted an action");
	};
	assert_eq!(
		declined.words(),
		"The reader stopped this turn, so it can act no further."
	);
	assert!(matches!(
		Ledger::standing_in(store.root(), incoming),
		Ok(Standing::CalledOff)
	));
	assert!(matches!(
		Ledger::standing_in(store.root(), TurnId(99)),
		Ok(Standing::NotRunning)
	));
}

#[test]
fn a_line_turn_names_each_line_that_asked_it_in_the_order_they_were_said() {
	use rooms_application::{agents::thread, room::line_ref::LineRef};
	let (_dir, store, mut ledger) = fresh("bot-ledger-askers");
	let mut lines = asked(&[1, 2, 3, 4]);
	for (at, (trigger, from)) in lines
		.triggers
		.iter_mut()
		.zip([Some("ann"), None, Some("Bo"), Some("ANN")])
		.enumerate()
	{
		trigger.from = from.map(Into::into);
		// The second line carries no reference, as an unnumbered direct line.
		trigger.said = from.and_then(|from| LineRef::new(at as u64 + 10, from, 500 + at as u64).ok());
	}
	let id = ledger.begin(&store, lines).unwrap();
	let said = |id, from, at| LineRef::new(id, from, at).unwrap();
	let asked = ledger.asked(id);
	assert_eq!(
		asked,
		thread::Asked::Lines {
			lines: vec![said(10, "ann", 500), said(12, "Bo", 502), said(13, "ANN", 503)]
		}
	);
}

#[test]
fn a_stop_survives_a_reload_and_a_finished_turn_refuses_it() {
	let (_dir, store, mut ledger) = fresh("bot-ledger-called-off");
	let id = ledger.begin(&store, asked(&[5])).unwrap();
	ledger.start_run(&store, id, 0).unwrap();
	assert!(!ledger.called_off(id));
	assert!(ledger.call_off(&store, id).unwrap());
	let mut reloaded = Ledger::load(&store).unwrap().unwrap();
	assert!(reloaded.called_off(id), "the stop is durable");
	reloaded
		.answer(&store, id, Content::Answer, vec![part("a", "")])
		.unwrap();
	assert!(!reloaded.call_off(&store, id).unwrap(), "a sending turn is not running");
	assert!(!reloaded.called_off(id));
}

/// A line moves out of its waiting turn into a working turn in one write: a
/// refused move and a write that never lands each leave the file and memory
/// as they were, and the waiting turn leaves once the line was all it held.
#[test]
fn a_waiting_line_steers_a_working_turn_in_one_write() {
	let (_dir, store, mut ledger) = fresh("bot-ledger-steer-from");
	let working = ledger.begin(&store, asked(&[1])).unwrap();
	let waiting = ledger.begin(&store, asked(&[2, 3])).unwrap();
	let started = ledger.begin(&store, asked(&[4])).unwrap();
	ledger.start_run(&store, started, 0).unwrap();
	let as_held = |ledger: &Ledger| {
		let file = std::fs::read(store.root().join(FILE)).unwrap();
		(file, ledger.encode().unwrap())
	};
	let refused = |ledger: &mut Ledger, from, into, line, why: &str| {
		let before = as_held(ledger);
		let moved = ledger.steer_from(&store, from, into, &event(line));
		assert!(
			matches!(&moved, Err(Error::State { reason, .. }) if reason == why),
			"{moved:?}"
		);
		assert!(before == as_held(ledger), "a refused move changed the ledger: {why}");
	};
	refused(
		&mut ledger,
		waiting,
		working,
		2,
		"a line moved into a turn that cannot take it",
	);
	ledger.start_run(&store, working, 0).unwrap();
	refused(
		&mut ledger,
		waiting,
		working,
		3,
		"a line moved that is not the first of its turn",
	);
	refused(
		&mut ledger,
		started,
		working,
		4,
		"a line moved out of a turn that has started",
	);
	let before = as_held(&ledger);
	let displaced = crate::bot::store::Displaced::new(store.root());
	let unwritten = ledger.steer_from(&store, waiting, working, &event(2));
	displaced.restore();
	assert!(matches!(unwritten, Err(Error::Storage(_))), "{unwritten:?}");
	assert!(
		before == as_held(&ledger),
		"a move that never landed changed the ledger"
	);
	assert!(!ledger.steer_from(&store, waiting, working, &event(2)).unwrap());
	let loaded = Ledger::load(&store).unwrap().unwrap();
	let seqs = |id| match loaded.phase(id) {
		Some(Phase::Running { asked, .. }) => asked.triggers.iter().map(|line| line.seq.0).collect::<Vec<_>>(),
		_ => panic!("turn {id:?} is not running"),
	};
	assert_eq!((seqs(working), seqs(waiting)), (vec![1, 2], vec![3]));
	let (finished, ended) = (ledger.finished(), ledger.ended());
	assert!(ledger.steer_from(&store, waiting, working, &event(3)).unwrap());
	let loaded = Ledger::load(&store).unwrap().unwrap();
	assert!(loaded.phase(waiting).is_none(), "the emptied waiting turn stayed");
	assert_eq!(loaded.open(), [working, started]);
	assert_eq!(
		(loaded.finished(), loaded.ended()),
		(finished, ended),
		"a number whose line moved counted as a turn that ran"
	);
	assert_eq!(loaded.moved_out, 1);
	// A ledger an earlier bot wrote has no count, which reads as none.
	let file = store.root().join(FILE);
	let mut written: serde_json::Value = serde_json::from_slice(&std::fs::read(&file).unwrap()).unwrap();
	written.as_object_mut().unwrap().remove("moved_out").unwrap();
	std::fs::write(&file, serde_json::to_vec(&written).unwrap()).unwrap();
	assert_eq!(Ledger::load(&store).unwrap().unwrap().moved_out, 0);
}
