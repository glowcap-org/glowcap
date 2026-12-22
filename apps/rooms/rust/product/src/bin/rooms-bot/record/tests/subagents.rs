use super::*;
use crate::bot::{record::subagents::MAX_RUNNING, reply::NO_REPLY};
use rooms_application::live::transcript::Content;

fn task(name: Option<&str>) -> Tool {
	Tool::Agent {
		name: name.map(str::to_owned),
		summary: Some("Find the loop".into()),
		task: "Find the retry loop.\nSay where it is.".into(),
	}
}

/// A step the subagent the tool use `key` began took.
fn inside(record: &mut Record, key: &str, act: Act, at: u64) {
	record.step(Step::of(act).within(Some(key)), at);
}

fn shown(transcript: &Transcript) -> Vec<(&str, &str, Status)> {
	transcript
		.entries()
		.iter()
		.map(|entry| (entry.label.as_str(), entry.title.as_str(), entry.status))
		.collect()
}

#[test]
fn a_handed_task_opens_the_subagents_transcript_before_the_entry_that_links_it() {
	let mut record = record();
	record.take();
	act(&mut record, begin("a", task(Some("scout"))), 1);
	let handed = record.take();
	let [Out::Open { number, state }, Out::Own(Change::Open(entry))] = &handed[..] else {
		panic!("{handed:?}");
	};
	assert_eq!(*number, Held(STOP.0 + 1));
	let head = state.head();
	assert_eq!(
		(head.title.as_str(), head.producer.as_str(), head.stop.as_ref()),
		("scout: Find the loop", "scout", None),
		"a subagent's transcript holds no control: stopping it is stopping the turn"
	);
	assert_eq!(shown(state), [("asked", "Find the retry loop.", Status::Done)]);
	assert_eq!(
		(entry.label.as_str(), entry.title.as_str(), entry.status),
		("subagent", "scout: Find the loop", Status::Active)
	);
	let Content::Body(Body::Child(linked)) = &entry.content else {
		panic!("{entry:?}");
	};
	assert_eq!((linked.kind.as_str(), linked.reference), ("transcript", *number));
	act(&mut record, begin("b", task(None)), 2);
	assert_eq!(last(&record).title, "Find the loop");
	assert!(
		matches!(&record.take()[0], Out::Open { state, .. } if state.head().producer == PRODUCER),
		"a subagent with no name is the agent's own"
	);
}

#[test]
fn a_subagents_steps_go_to_its_transcript_in_order_and_its_answer_closes_it() {
	let mut record = record();
	act(&mut record, begin("a", task(Some("scout"))), 1);
	inside(&mut record, "a", begin("r", run("grep -rn retry")), 2);
	act(&mut record, Act::Prose("Meanwhile I read the docs.".into()), 3);
	inside(&mut record, "a", end("r", false, "retry.rs:12"), 4);
	inside(&mut record, "a", Act::Prose(NO_REPLY.into()), 5);
	act(&mut record, end("a", false, "It is in retry.rs."), 6);
	assert_eq!(words(&record), ["asked", "subagent", "said"]);
	assert_eq!(entries(&record)[1].status, Status::Done);
	let handed = record.take();
	assert_eq!(replayed(&handed), *record.transcript());
	let under = replayed_under(&handed);
	let subagent = &under[&(STOP.0 + 1)];
	assert_eq!(
		shown(subagent),
		[
			("asked", "Find the retry loop.", Status::Done),
			("run", "grep -rn retry", Status::Done),
			("said", NO_REPLY, Status::Done),
		],
		"a subagent declines no reply, and its own words stand for its answer"
	);
	assert!(subagent.entries()[2].outlined, "the subagent outlines its own words");
	assert_eq!(subagent.head().progress, Progress::Closed(Ending::Done));
	inside(&mut record, "a", Act::Prose("late".into()), 7);
	assert_eq!(
		words(&record),
		["asked", "subagent", "said", "said"],
		"a step after its end is the agent's"
	);
}

#[test]
fn a_subagent_whose_words_never_arrived_says_the_answer_it_gave() {
	let mut record = record();
	act(&mut record, begin("a", task(Some("scout"))), 1);
	act(&mut record, begin("b", task(Some("scout"))), 2);
	act(&mut record, end("a", false, "It is in retry.rs."), 3);
	act(&mut record, end("b", true, "Gave up."), 4);
	let under = replayed_under(&record.take());
	let ends: Vec<_> = under
		.values()
		.map(|subagent| (shown(subagent)[1..].to_vec(), subagent.head().progress))
		.collect();
	assert_eq!(
		ends,
		[
			(
				vec![("said", "It is in retry.rs.", Status::Done)],
				Progress::Closed(Ending::Done)
			),
			(
				vec![("said", "Gave up.", Status::Done)],
				Progress::Closed(Ending::Failed)
			),
		]
	);
	assert_eq!(entries(&record)[2].status, Status::Failed);
}

#[test]
fn a_subagent_whose_cut_answer_stands_for_its_words_says_it_as_trimmed() {
	let mut record = record();
	act(&mut record, begin("a", task(Some("scout"))), 1);
	act(&mut record, cut_end("a", false, "It is in"), 2);
	let under = replayed_under(&record.take());
	let subagent = &under[&(STOP.0 + 1)];
	let said = &subagent.entries()[1];
	assert_eq!(
		(said.label.as_str(), &said.content, said.status),
		("said", &Content::Trimmed, Status::Done)
	);
	assert_eq!(subagent.head().progress, Progress::Closed(Ending::Done));
}

#[test]
fn a_turn_that_closes_closes_each_subagent_still_running_by_how_the_turn_ended() {
	for (ending, under_ending) in [
		(Ending::Done, Ending::Lost),
		(Ending::Stopped, Ending::Stopped),
		(Ending::Failed, Ending::Failed),
		(Ending::Lost, Ending::Lost),
	] {
		let mut record = record();
		act(&mut record, begin("a", task(Some("scout"))), 1);
		inside(&mut record, "a", begin("r", run("sleep 9")), 2);
		record.close(ending, 3);
		let handed = record.take();
		let closes = handed
			.iter()
			.position(|out| matches!(out, Out::Own(Change::Progress(_))));
		let last_under = handed.iter().rposition(|out| matches!(out, Out::Under { .. }));
		assert!(last_under < closes, "the subagent closes before the turn");
		let under = replayed_under(&handed);
		let subagent = &under[&(STOP.0 + 1)];
		assert_eq!(subagent.head().progress, Progress::Closed(under_ending), "{ending:?}");
		assert!(subagent.entries().iter().all(|entry| entry.status.settled()));
		let row = entries(&record)
			.iter()
			.find(|entry| entry.label.as_str() == "subagent")
			.unwrap();
		assert_eq!(
			row.status,
			Status::Failed,
			"the row shows how its card ended: {ending:?}"
		);
	}
}

#[test]
fn an_answer_longer_than_one_entry_is_said_whole_in_the_subagents_transcript() {
	let mut record = record();
	act(&mut record, begin("a", task(Some("scout"))), 1);
	let answer = format!("{}{}", "a".repeat(MAX_BODY_BYTES), "b".repeat(100));
	act(&mut record, end("a", false, &answer), 2);
	let under = replayed_under(&record.take());
	let said: String = under[&(STOP.0 + 1)].entries()[1..].iter().map(text).collect();
	assert_eq!(said, answer);
}

#[test]
fn past_the_most_running_at_once_a_task_reads_as_the_task_and_its_answer_beside_the_agents_own_steps() {
	let mut record = record();
	for key in 0..MAX_RUNNING {
		act(&mut record, begin(&key.to_string(), task(Some("scout"))), 1);
	}
	act(&mut record, begin("over", task(Some("scout"))), 2);
	assert_eq!(
		(last(&record).label.as_str(), exchange(last(&record))),
		("task", ("Find the retry loop.\nSay where it is.", ""))
	);
	inside(&mut record, "over", Act::Prose("found".into()), 3);
	act(&mut record, end("over", false, "retry.rs"), 4);
	assert_eq!(text(&entries(&record)[MAX_RUNNING + 2]), "found");
	assert_eq!(exchange(&entries(&record)[MAX_RUNNING + 1]).1, "retry.rs");
	act(&mut record, end("0", false, "done"), 5);
	act(&mut record, begin("next", task(Some("scout"))), 6);
	assert_eq!(
		last(&record).label.as_str(),
		"subagent",
		"an ended subagent frees its place"
	);
	assert_eq!(replayed_under(&record.take()).len(), MAX_RUNNING + 1);
}

#[test]
fn a_task_begun_again_under_a_running_key_takes_its_steps_and_its_end() {
	let mut record = record();
	act(&mut record, begin("a", task(Some("scout"))), 1);
	act(&mut record, begin("a", task(Some("scout"))), 2);
	inside(&mut record, "a", begin("r", run("ls")), 3);
	act(&mut record, end("a", false, "found"), 4);
	let under = replayed_under(&record.take());
	let (first, latest) = (&under[&(STOP.0 + 1)], &under[&(STOP.0 + 2)]);
	assert_eq!(
		shown(first).len(),
		1,
		"the first takes nothing once its key is begun again"
	);
	assert_eq!(first.head().progress, Progress::Working, "it closes with the turn");
	assert_eq!(
		shown(latest)[1..],
		[("run", "ls", Status::Done), ("said", "found", Status::Done)]
	);
	assert_eq!(latest.head().progress, Progress::Closed(Ending::Done));
	assert_eq!(record.unplaced().repeated_begin, 1);
}

#[test]
fn a_run_that_fails_and_is_retried_ends_its_tool_uses_and_subagents() {
	let mut record = record();
	act(&mut record, begin("a", task(Some("scout"))), 1);
	act(&mut record, begin("t", run("cargo test")), 2);
	record.retrying("the agent crashed", 3);
	assert_eq!(
		entries(&record)[1..3]
			.iter()
			.map(|entry| entry.status)
			.collect::<Vec<_>>(),
		[Status::Failed, Status::Failed],
		"what the failed run began ended with it"
	);
	let under = replayed_under(&record.take());
	assert_eq!(under[&(STOP.0 + 1)].head().progress, Progress::Closed(Ending::Lost));
	inside(&mut record, "a", Act::Prose("late".into()), 4);
	act(&mut record, end("t", false, "ok"), 5);
	assert_eq!(words(&record).last(), Some(&"said"), "a late step is the agent's");
	assert_eq!(
		record.unplaced().unknown_end,
		1,
		"a key of the failed run pairs nothing"
	);
	act(&mut record, begin("b", task(Some("scout"))), 6);
	assert_eq!(
		last(&record).label.as_str(),
		"subagent",
		"the retry hands tasks on again"
	);
}
