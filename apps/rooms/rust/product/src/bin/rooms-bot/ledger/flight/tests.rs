use super::super::{
	Attempt, Content, Ledger, Phase, Replaced, TurnId,
	tests::{asked, event, fresh, part, replaced},
};
use super::{AgentLine, Slot};
use crate::bot::rooms::Spot;
use crate::bot::{
	error::Error,
	rooms::{Base, Does, LineLinks, transcript_links},
};

fn links() -> LineLinks {
	transcript_links()
}

fn sent_at(base: u64) -> Attempt {
	Attempt::Sent {
		base: Base(base),
		after: event(1),
		looks: 0,
	}
}

/// A running turn that began its agent line under operation `agent`.
fn posting(ledger: &mut Ledger, store: &crate::bot::store::Store) -> TurnId {
	let id = ledger.begin(store, asked(&[1])).unwrap();
	ledger
		.begin_agent_line(store, id, "agent".into(), links(), Spot::default())
		.unwrap();
	id
}

#[test]
fn a_running_turn_begins_its_agent_line_durably_and_a_reload_reads_it() {
	let (_dir, store, mut ledger) = fresh("bot-agent-begin");
	let id = posting(&mut ledger, &store);
	let held = AgentLine::Posting {
		operation: "agent".into(),
		links: links(),
		place: Spot::default(),
		attempt: Attempt::Unsent,
	};
	assert_eq!(ledger.agent_line(id), Some(&held));
	let reloaded = Ledger::load(&store).unwrap().unwrap();
	assert_eq!(reloaded.agent_line(id), Some(&held));
	assert!(ledger.is_settled());
}

#[test]
fn an_agent_line_begins_only_for_a_running_turn_that_has_none() {
	let (_dir, store, mut ledger) = fresh("bot-agent-begin-refused");
	let id = posting(&mut ledger, &store);
	let again = ledger.begin_agent_line(&store, id, "other".into(), links(), Spot::default());
	assert!(matches!(again, Err(Error::State { .. })), "{again:?}");
	ledger.part_sent(&store, id, Some(7)).unwrap();
	assert!(
		ledger
			.begin_agent_line(&store, id, "other".into(), links(), Spot::default())
			.is_err(),
		"a posted agent line began again"
	);
	let without = ledger.begin(&store, asked(&[2])).unwrap();
	ledger
		.begin_agent_line(&store, without, "w".into(), links(), Spot::default())
		.unwrap();
	ledger.part_sent(&store, without, None).unwrap();
	assert!(
		ledger
			.begin_agent_line(&store, without, "w2".into(), links(), Spot::default())
			.is_err(),
		"a turn without an agent line began one"
	);
	let sending = ledger.begin(&store, asked(&[3])).unwrap();
	ledger
		.answer(&store, sending, Content::Answer, vec![part("a", "x")])
		.unwrap();
	assert!(
		ledger
			.begin_agent_line(&store, sending, "s".into(), links(), Spot::default())
			.is_err(),
		"a sending turn began an agent line"
	);
	assert!(
		ledger
			.begin_agent_line(&store, TurnId(99), "m".into(), links(), Spot::default())
			.is_err()
	);
	assert_eq!(ledger.agent_line(sending), None);
}

#[test]
fn a_posting_agent_line_is_the_line_in_flight_whatever_the_phase() {
	let (_dir, store, mut ledger) = fresh("bot-agent-in-flight");
	let id = posting(&mut ledger, &store);
	let flight = ledger.in_flight(id).unwrap();
	assert_eq!(
		(flight.slot, flight.operation.as_str(), flight.text.as_str()),
		(Slot::Agent, "agent", "")
	);
	assert_eq!(
		flight.does,
		Does::Say {
			links: links(),
			place: Spot::default()
		}
	);
	assert_eq!(flight.attempt, Attempt::Unsent);
	// A turn that fixed its reply while the agent line posts settles it first.
	ledger
		.answer(&store, id, Content::Answer, vec![part("a", "one")])
		.unwrap();
	assert_eq!(ledger.in_flight(id).unwrap().slot, Slot::Agent);
	assert_eq!(ledger.in_flight(id).unwrap().operation, "agent");
}

#[test]
fn the_first_reply_line_after_a_posted_agent_line_rewrites_it_and_every_other_is_a_say() {
	let (_dir, store, mut ledger) = fresh("bot-agent-rewrite");
	let id = posting(&mut ledger, &store);
	ledger.part_sent(&store, id, Some(7)).unwrap();
	assert_eq!(
		ledger.agent_line(id),
		Some(&AgentLine::Posted {
			line: 7,
			replies: Spot::default()
		})
	);
	assert_eq!(ledger.in_flight(id), None, "a running turn has no reply line in flight");
	ledger
		.answer(&store, id, Content::Answer, vec![part("a", "one"), part("b", "two")])
		.unwrap();
	let first = ledger.in_flight(id).unwrap();
	assert_eq!(
		(first.slot, &first.does, first.text.as_str()),
		(Slot::Reply, &Does::Rewrite { line: 7 }, "one")
	);
	ledger.part_sent(&store, id, None).unwrap();
	let second = ledger.in_flight(id).unwrap();
	assert_eq!((&second.does, second.text.as_str()), (&Does::plain(), "two"));
	assert_eq!(
		ledger.agent_line(id),
		Some(&AgentLine::Posted {
			line: 7,
			replies: Spot::default()
		}),
		"a settled reply line moved the agent line"
	);
}

#[test]
fn every_reply_line_is_a_say_when_the_turn_has_no_agent_line_or_goes_on_without_one() {
	let (_dir, store, mut ledger) = fresh("bot-agent-none");
	let none = ledger.begin(&store, asked(&[1])).unwrap();
	ledger
		.answer(&store, none, Content::Answer, vec![part("a", "x")])
		.unwrap();
	assert_eq!(ledger.in_flight(none).unwrap().does, Does::plain());
	let without = posting(&mut ledger, &store);
	ledger.part_sent(&store, without, None).unwrap();
	assert_eq!(
		ledger.agent_line(without),
		Some(&AgentLine::Without {
			replies: Spot::default()
		})
	);
	ledger
		.answer(&store, without, Content::Answer, vec![part("b", "y")])
		.unwrap();
	assert_eq!(ledger.in_flight(without).unwrap().does, Does::plain());
}

#[test]
fn the_attempt_of_a_posting_agent_line_moves_by_the_same_table_as_a_reply_line() {
	let (_dir, store, mut ledger) = fresh("bot-agent-attempt");
	let id = posting(&mut ledger, &store);
	assert!(
		ledger
			.attempt(&store, id, Attempt::Committed { base: Base(3) })
			.is_err(),
		"an unsent agent line committed"
	);
	ledger.attempt(&store, id, sent_at(3)).unwrap();
	assert!(
		ledger.attempt(&store, id, sent_at(4)).is_err(),
		"an agent line's operation changed its base"
	);
	assert_eq!(ledger.sent(), vec!["agent".to_owned()]);
	ledger
		.attempt(&store, id, Attempt::Committed { base: Base(3) })
		.unwrap();
	assert!(ledger.attempt(&store, id, sent_at(3)).is_err());
	ledger
		.attempt(&store, id, Attempt::Releasing { base: Base(3) })
		.unwrap();
	let Some(AgentLine::Posting { attempt, .. }) = ledger.agent_line(id) else {
		panic!("the agent line stopped posting");
	};
	assert_eq!(attempt, &Attempt::Releasing { base: Base(3) });
}

#[test]
fn an_agent_line_gets_a_new_operation_only_after_it_was_sent() {
	let (_dir, store, mut ledger) = fresh("bot-agent-reissue");
	let id = posting(&mut ledger, &store);
	assert!(
		ledger.reissue(&store, id, "again".into()).is_err(),
		"an unsent agent line got a new operation"
	);
	ledger.attempt(&store, id, sent_at(2)).unwrap();
	ledger.reissue(&store, id, "again".into()).unwrap();
	let flight = ledger.in_flight(id).unwrap();
	assert_eq!((flight.operation.as_str(), flight.attempt), ("again", Attempt::Unsent));
	assert_eq!(
		flight.does,
		Does::Say {
			links: links(),
			place: Spot::default()
		},
		"a reissue dropped the links"
	);
}

#[test]
fn a_settled_agent_line_is_posted_with_its_number_or_without() {
	let (_dir, store, mut ledger) = fresh("bot-agent-settle");
	let numbered = posting(&mut ledger, &store);
	ledger.part_sent(&store, numbered, Some(3)).unwrap();
	assert_eq!(
		ledger.agent_line(numbered),
		Some(&AgentLine::Posted {
			line: 3,
			replies: Spot::default()
		})
	);
	let unknown = posting(&mut ledger, &store);
	ledger.part_sent(&store, unknown, None).unwrap();
	assert_eq!(
		ledger.agent_line(unknown),
		Some(&AgentLine::Without {
			replies: Spot::default()
		})
	);
	assert!(
		ledger.part_sent(&store, unknown, None).is_err(),
		"a running turn settled a line it never had in flight"
	);
}

#[test]
fn an_agent_line_settled_by_its_echo_leaves_the_turn_without_one_and_records_the_line_in_one_write() {
	let (_dir, store, mut ledger) = fresh("bot-agent-replaced");
	let id = posting(&mut ledger, &store);
	let record = Replaced {
		does: Does::Say {
			links: links(),
			place: Spot::default(),
		},
		..replaced("agent")
	};
	ledger.part_replaced(&store, id, record.clone()).unwrap();
	assert_eq!(
		ledger.agent_line(id),
		Some(&AgentLine::Without {
			replies: Spot::default()
		})
	);
	assert_eq!(ledger.replaced(), [record]);
	let reloaded = Ledger::load(&store).unwrap().unwrap();
	assert_eq!(
		reloaded.agent_line(id),
		Some(&AgentLine::Without {
			replies: Spot::default()
		})
	);
	assert_eq!(reloaded.replaced().len(), 1);
}

#[test]
fn a_rewrite_the_session_refused_for_good_becomes_an_ordinary_line_under_a_new_operation() {
	let (_dir, store, mut ledger) = fresh("bot-agent-rewrite-refused");
	let id = posting(&mut ledger, &store);
	assert!(
		ledger.rewrite_refused(&store, id, "x".into()).is_err(),
		"a posting agent line was refused as a rewrite"
	);
	ledger.part_sent(&store, id, Some(5)).unwrap();
	ledger
		.answer(&store, id, Content::Answer, vec![part("a", "one"), part("b", "two")])
		.unwrap();
	ledger.attempt(&store, id, sent_at(2)).unwrap();
	ledger.rewrite_refused(&store, id, "plain".into()).unwrap();
	assert_eq!(
		ledger.agent_line(id),
		Some(&AgentLine::Without {
			replies: Spot::default()
		})
	);
	let flight = ledger.in_flight(id).unwrap();
	assert_eq!(
		(
			flight.operation.as_str(),
			flight.text.as_str(),
			&flight.does,
			flight.attempt
		),
		("plain", "one", &Does::plain(), Attempt::Unsent)
	);
}

#[test]
fn a_rewrite_is_refused_only_while_it_is_the_first_line_and_the_session_has_not_taken_it() {
	let (_dir, store, mut ledger) = fresh("bot-agent-rewrite-refused-states");
	let id = posting(&mut ledger, &store);
	ledger.part_sent(&store, id, Some(5)).unwrap();
	ledger
		.answer(&store, id, Content::Answer, vec![part("a", "one"), part("b", "two")])
		.unwrap();
	ledger.attempt(&store, id, sent_at(2)).unwrap();
	ledger
		.attempt(&store, id, Attempt::Committed { base: Base(2) })
		.unwrap();
	assert!(
		ledger.rewrite_refused(&store, id, "late".into()).is_err(),
		"a committed rewrite was refused"
	);
	ledger.part_sent(&store, id, None).unwrap();
	assert!(
		ledger.rewrite_refused(&store, id, "second".into()).is_err(),
		"a second line was refused as a rewrite"
	);
	let none = ledger.begin(&store, asked(&[2])).unwrap();
	ledger
		.answer(&store, none, Content::Answer, vec![part("c", "x")])
		.unwrap();
	assert!(
		ledger.rewrite_refused(&store, none, "n".into()).is_err(),
		"a say was refused as a rewrite"
	);
}

#[test]
fn a_failure_line_never_replaces_a_posting_agent_line() {
	let (_dir, store, mut ledger) = fresh("bot-agent-fail-rest");
	let id = posting(&mut ledger, &store);
	assert!(ledger.fail_rest(&store, id, part("f", "failed")).is_err());
	ledger.part_sent(&store, id, Some(1)).unwrap();
	ledger
		.answer(&store, id, Content::Answer, vec![part("a", "x")])
		.unwrap();
	ledger.fail_rest(&store, id, part("f", "failed")).unwrap();
	let flight = ledger.in_flight(id).unwrap();
	assert_eq!(
		(&flight.does, flight.text.as_str()),
		(&Does::Rewrite { line: 1 }, "failed"),
		"a failure line fills in the agent line"
	);
}

#[test]
fn the_agent_line_goes_when_its_turn_is_done() {
	let (_dir, store, mut ledger) = fresh("bot-agent-done");
	let id = posting(&mut ledger, &store);
	ledger.done(&store, id).unwrap();
	assert_eq!(ledger.agent_line(id), None);
	assert!(
		!std::fs::read_to_string(store.root().join("turns.json"))
			.unwrap()
			.contains("agent")
	);
}

#[test]
fn a_turn_whose_agent_line_was_sent_and_is_not_settled_cannot_close() {
	let (_dir, store, mut ledger) = fresh("bot-agent-done-in-flight");
	let id = posting(&mut ledger, &store);
	ledger.attempt(&store, id, sent_at(2)).unwrap();
	assert!(ledger.done(&store, id).is_err(), "a sent agent line was dropped");
	assert!(matches!(ledger.agent_line(id), Some(AgentLine::Posting { .. })));
	ledger
		.attempt(&store, id, Attempt::Committed { base: Base(2) })
		.unwrap();
	assert!(ledger.done(&store, id).is_err(), "a committed agent line was dropped");
	ledger.part_sent(&store, id, Some(7)).unwrap();
	ledger.done(&store, id).unwrap();
	assert_eq!(ledger.agent_line(id), None);
}

#[test]
fn a_ledger_holding_an_agent_line_of_no_open_turn_or_a_posting_one_beside_a_sent_line_is_refused() {
	let (_dir, store, mut ledger) = fresh("bot-agent-load");
	let id = posting(&mut ledger, &store);
	let file = store.root().join("turns.json");
	let good = std::fs::read_to_string(&file).unwrap();
	let mut document: serde_json::Value = serde_json::from_str(&good).unwrap();
	document["agent"]["9"] = document["agent"][id.0.to_string()].clone();
	std::fs::write(&file, document.to_string()).unwrap();
	assert!(matches!(Ledger::load(&store), Err(Error::Unreadable { .. })));
	ledger.part_sent(&store, id, Some(2)).unwrap();
	ledger
		.answer(&store, id, Content::Answer, vec![part("a", "x")])
		.unwrap();
	ledger.done(&store, id).unwrap();
	let mut document: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(&file).unwrap()).unwrap();
	document["agent"] = serde_json::json!({ id.0.to_string(): {"state": "without"} });
	std::fs::write(&file, document.to_string()).unwrap();
	assert!(
		matches!(Ledger::load(&store), Err(Error::Unreadable { .. })),
		"a finished turn kept its agent line"
	);
	let other = ledger.begin(&store, asked(&[3])).unwrap();
	ledger
		.answer(&store, other, Content::Answer, vec![part("b", "y")])
		.unwrap();
	ledger.attempt(&store, other, sent_at(1)).unwrap();
	let mut document: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(&file).unwrap()).unwrap();
	document["agent"] = serde_json::json!({
		other.0.to_string(): {"state": "posting", "operation": "z", "attempt": "unsent"}
	});
	std::fs::write(&file, document.to_string()).unwrap();
	assert!(
		matches!(Ledger::load(&store), Err(Error::Unreadable { .. })),
		"a posting agent line stood beside a sent reply line"
	);
}

#[test]
fn a_ledger_written_before_agent_lines_loads_and_saves_unchanged() {
	let (_dir, store, mut ledger) = fresh("bot-agent-old");
	let id = ledger.begin(&store, asked(&[1])).unwrap();
	ledger
		.answer(&store, id, Content::Answer, vec![part("a", "one"), part("b", "two")])
		.unwrap();
	ledger.attempt(&store, id, sent_at(2)).unwrap();
	ledger.part_replaced(&store, id, replaced("a")).unwrap();
	let file = store.root().join("turns.json");
	let written = std::fs::read_to_string(&file).unwrap();
	let before: serde_json::Value = serde_json::from_str(&written).unwrap();
	assert!(
		before.get("agent").is_none() && !written.contains("\"does\""),
		"an ordinary turn wrote what only an agent line owns: {written}"
	);
	assert_eq!(
		OLD_LEDGER.parse::<serde_json::Value>().unwrap(),
		before,
		"the fixture is no longer what an ordinary turn writes"
	);
	std::fs::write(&file, OLD_LEDGER).unwrap();
	let loaded = Ledger::load(&store).unwrap().unwrap();
	assert!(matches!(loaded.phase(id), Some(Phase::Sending { .. })));
	let saved: serde_json::Value = serde_json::from_slice(&loaded.encode().unwrap()).unwrap();
	assert_eq!(saved, before, "saving a loaded ledger changed what it held");
}

/// A ledger as the bot wrote it before turns had agent lines.
const OLD_LEDGER: &str = r#"{"cursor":"","cursor_seq":0,"next_turn":1,"notices":0,"turns":[{"id":0,"phase":"sending","conversation":"c1","covered":{"events":["e1"],"last":1},"content":"answer","parts":[{"operation":"a","text":"one"},{"operation":"b","text":"two"}],"sent":1,"attempt":"unsent"}],"replaced":[{"operation":"a","base":1,"conversation":"c1","text":"text"}],"left":[],"replaced_actions":[],"unlisted":null}"#;

/// A turn opens its agent line before its first run is recorded, so its row
/// still reads as never run. Its line has been shown as the agent's, so it
/// stays in its own turn.
#[test]
fn a_line_whose_turn_opened_its_agent_line_does_not_move() {
	let (_dir, store, mut ledger) = fresh("bot-agent-unmoved");
	let working = ledger.begin(&store, asked(&[1])).unwrap();
	ledger.start_run(&store, working, 0).unwrap();
	let opened = ledger.begin(&store, asked(&[2])).unwrap();
	ledger
		.begin_agent_line(&store, opened, "agent".into(), links(), Spot::default())
		.unwrap();
	assert!(!ledger.can_steer_from(opened, working, &event(2)));
	let moved = ledger.steer_from(&store, opened, working, &event(2));
	assert!(
		matches!(&moved, Err(Error::State { reason, .. }) if reason == "a line moved out of a turn that has started"),
		"{moved:?}"
	);
	assert!(ledger.phase(opened).is_some());
	assert!(ledger.agent_line(opened).is_some());
}
