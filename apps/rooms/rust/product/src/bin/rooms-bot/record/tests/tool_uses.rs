//! Tool uses, checklists, and the keys that pair them.
use super::*;

#[test]
fn a_tool_use_opens_active_and_its_end_settles_it_with_the_result() {
	let mut record = record();
	act(&mut record, begin("a", run("ls -la")), 10);
	act(&mut record, begin("b", Tool::Search { pattern: "todo".into() }), 11);
	assert_eq!(
		(last(&record).status, last(&record).label.as_str()),
		(Status::Active, "search")
	);
	act(&mut record, end("b", true, "no match"), 20);
	act(&mut record, end("a", false, "total 0"), 30);
	let run = &entries(&record)[1];
	assert_eq!(
		(run.status, run.ended, run.title.as_str()),
		(Status::Done, Some(30), "ls -la")
	);
	assert_eq!(exchange(run), ("ls -la", "total 0"));
	let search = &entries(&record)[2];
	assert_eq!((search.status, search.ended), (Status::Failed, Some(20)));
	assert_eq!(exchange(search), ("todo", "no match"));
}

#[test]
fn a_task_handed_to_a_subagent_is_named_by_who_took_it_and_what_it_is_about() {
	let mut record = record();
	let handed = |name: Option<&str>, summary: Option<&str>| Tool::Agent {
		name: name.map(str::to_owned),
		summary: summary.map(str::to_owned),
		task: "Find the retry loop.\nSay where it is.".into(),
		steps_named: true,
	};
	act(&mut record, begin("a", handed(Some("scout"), Some("Find the loop"))), 1);
	let entry = last(&record);
	assert_eq!(
		(entry.label.as_str(), entry.title.as_str(), entry.status),
		("subagent", "scout: Find the loop", Status::Active)
	);
	act(&mut record, begin("b", handed(Some("scout"), None)), 3);
	assert_eq!(last(&record).title, "scout: Find the retry loop.");
	act(&mut record, begin("c", handed(None, None)), 4);
	assert_eq!(last(&record).title, "Find the retry loop.");
}

#[test]
fn an_end_with_no_begin_or_a_second_end_changes_nothing_and_is_counted() {
	let mut record = record();
	act(&mut record, begin("a", run("ls")), 1);
	act(&mut record, end("a", false, "ok"), 2);
	let before = (record.transcript().clone(), record.take().len());
	act(&mut record, end("a", true, "again"), 3);
	act(&mut record, end("zzz", false, ""), 4);
	assert_eq!(*record.transcript(), before.0);
	assert!(record.take().is_empty());
	assert_eq!((record.unplaced().repeated_end, record.unplaced().unknown_end), (1, 1));
	assert!(record.unplaced().any());
}

#[test]
fn an_edit_is_a_diff_of_the_exact_path_with_a_failure_noted_in_it() {
	let mut record = record();
	let edit = Edit::Patch {
		hunks: "-a\n-b\n+c\n".into(),
	};
	act(
		&mut record,
		begin(
			"e",
			Tool::Edit {
				path: "/work/src/m.rs".into(),
				edit,
			},
		),
		1,
	);
	let entry = last(&record);
	assert_eq!((entry.label.as_str(), entry.title.as_str()), ("edit", "src/m.rs"));
	assert_eq!(
		body(entry),
		&Body::Diff {
			path: "/work/src/m.rs".into(),
			patch: "-a\n-b\n+c\n".into()
		}
	);
	act(&mut record, end("e", true, "no match"), 2);
	let Body::Diff { patch, .. } = body(last(&record)) else {
		panic!()
	};
	assert_eq!(patch, "-a\n-b\n+c\n\\ no match\n");
	assert_eq!(last(&record).status, Status::Failed);
	act(
		&mut record,
		begin(
			"w",
			Tool::Edit {
				path: "/work/n.txt".into(),
				edit: Edit::Patch {
					hunks: "+x\n+y\n".into(),
				},
			},
		),
		3,
	);
	assert!(matches!(body(last(&record)), Body::Diff { patch, .. } if patch == "+x\n+y\n"));
	act(&mut record, end("w", false, "created"), 4);
	assert!(matches!(body(last(&record)), Body::Diff { patch, .. } if patch == "+x\n+y\n"));
	assert_eq!(last(&record).status, Status::Done);
}

#[test]
fn titles_are_one_flat_line_cut_where_the_kind_would_refuse() {
	let mut record = record();
	let command = format!("echo \u{202e}one\ttwo\n{}", "é".repeat(300));
	act(&mut record, begin("a", run(&command)), 1);
	assert_eq!(last(&record).title, "echo  one two");
	let long = "é".repeat(300);
	act(&mut record, begin("b", run(&long)), 2);
	let entry = last(&record);
	assert!(entry.title.len() <= rooms_application::live::plain::MAX_TITLE_BYTES && entry.title.len() > 190);
	assert!(long.starts_with(&entry.title));
	assert_eq!(exchange(entry), (long.as_str(), ""));
	assert_eq!(record.unplaced().refused, 0);
}

#[test]
fn a_path_is_shown_from_the_working_directory_or_the_bot_home() {
	let places = places();
	assert_eq!(places.shown("/work/a/b.rs"), "a/b.rs");
	assert_eq!(places.shown("/work"), ".");
	assert_eq!(places.shown("/bot/memory/x.md"), "~/memory/x.md");
	assert_eq!(places.shown("/bot"), "~");
	assert_eq!(places.shown("/workshop/a"), "/workshop/a");
	assert_eq!(places.shown("/etc/hosts"), "/etc/hosts");
	assert_eq!(places.shown("relative/p"), "relative/p");
	assert_eq!(places.shown("/work/../etc/p"), "/work/../etc/p");
	assert_eq!(places.shown("/bot/m/../n"), "/bot/m/../n");
	let nested = Places {
		workdir: "/bot/work".into(),
		home: "/bot".into(),
		inbox: Some("/bot/state/inbox".into()),
	};
	assert_eq!(nested.shown("/bot/work/a"), "a");
	assert_eq!(nested.shown("/bot/other"), "~/other");
	assert_eq!(nested.shown("/bot/state/inbox/42/photo.png"), "inbox/42/photo.png");
}

#[test]
fn a_body_the_kind_refuses_is_trimmed_and_the_entry_stays() {
	let mut record = record();
	let command = "x".repeat(MAX_BODY_BYTES + 1);
	act(&mut record, begin("a", run(&command)), 1);
	assert_eq!(last(&record).content, Content::Trimmed);
	act(&mut record, end("a", false, "ok"), 2);
	assert_eq!(last(&record).status, Status::Done);
	act(&mut record, begin("b", run("ls")), 3);
	act(&mut record, end("b", false, &"y".repeat(MAX_BODY_BYTES)), 4);
	assert_eq!(
		(&last(&record).content, last(&record).status),
		(&Content::Trimmed, Status::Done)
	);
	assert_eq!(replayed(&record.take()), *record.transcript());
}

#[test]
fn a_cut_tool_use_shows_a_trimmed_body_and_settles() {
	let mut record = record();
	act(&mut record, begin("a", run("make")), 1);
	act(&mut record, cut_end("a", false, "the first part"), 2);
	assert_eq!(
		(&last(&record).content, last(&record).status),
		(&Content::Trimmed, Status::Done)
	);
	assert_eq!(replayed(&record.take()), *record.transcript());
}

#[test]
fn a_cut_edit_keeps_its_diff_and_a_failed_one_its_note() {
	let mut record = record();
	let edit = |path: &str| Tool::Edit {
		path: path.into(),
		edit: Edit::Patch { hunks: "+x\n".into() },
	};
	act(&mut record, begin("w", edit("/work/n.txt")), 1);
	act(&mut record, cut_end("w", false, "created"), 2);
	assert!(matches!(body(last(&record)), Body::Diff { patch, .. } if patch == "+x\n"));
	assert_eq!(last(&record).status, Status::Done);
	act(&mut record, begin("f", edit("/work/m.txt")), 3);
	act(&mut record, cut_end("f", true, "no match"), 4);
	assert!(matches!(body(last(&record)), Body::Diff { patch, .. } if patch == "+x\n\\ no match\n"));
	assert_eq!(last(&record).status, Status::Failed);
}

#[test]
fn a_checklist_is_one_entry_rewritten_and_its_end_shows_nothing() {
	let mut record = record();
	let plan = |items: Vec<Item>| Act::Plan {
		key: Some("p".into()),
		items,
	};
	act(
		&mut record,
		plan(vec![item("a", ItemState::Active), item("b", ItemState::Pending)]),
		1,
	);
	act(&mut record, end("p", false, "Todos modified"), 2);
	act(&mut record, begin("c", run("ls")), 3);
	act(&mut record, end("c", false, ""), 4);
	let items = vec![item("a", ItemState::Done), item("b", ItemState::Active)];
	act(
		&mut record,
		Act::Plan {
			key: Some("q".into()),
			items: items.clone(),
		},
		5,
	);
	assert_eq!(words(&record), ["asked", "plan", "run"]);
	let plan = &entries(&record)[1];
	assert_eq!(
		(plan.title.as_str(), plan.status, body(plan)),
		("1 of 2 done", Status::Active, &Body::List(items))
	);
	act(&mut record, end("q", true, "bad"), 6);
	assert_eq!(last(&record).label.as_str(), "notice");
	assert_eq!(record.unplaced().unknown_end, 0);
}

#[test]
fn checklist_items_are_plain_lines_and_the_kinds_count_is_kept() {
	let mut record = record();
	let many: Vec<Item> = (0..70)
		.map(|i| item(&format!("step {i}\nmore"), ItemState::Pending))
		.collect();
	act(
		&mut record,
		Act::Plan {
			key: Some("p".into()),
			items: many,
		},
		1,
	);
	let Body::List(items) = body(last(&record)) else {
		panic!()
	};
	assert_eq!((items.len(), items[0].text.as_str()), (64, "step 0"));
	assert_eq!(record.unplaced().cut_items, 6);
}

#[test]
fn a_subagents_checklist_does_not_replace_the_agents_own() {
	let mut record = record();
	act(
		&mut record,
		Act::Plan {
			key: Some("p".into()),
			items: vec![item("mine", ItemState::Active)],
		},
		1,
	);
	let theirs = Step::of(Act::Plan {
		key: Some("q".into()),
		items: vec![item("theirs", ItemState::Active)],
	})
	.within(Some("t"));
	record.step(theirs, false, 2);
	assert_eq!(words(&record), ["asked", "plan", "plan"]);
	assert_eq!(entries(&record)[2].status, Status::Done);
	assert!(matches!(body(&entries(&record)[1]), Body::List(items) if items[0].text == "mine"));
}

#[test]
fn a_line_nothing_fits_is_shown_raw_and_a_notice_is_in_the_bots_words() {
	let mut record = record();
	let odd = |name: &str| Act::Raw {
		name: name.into(),
		line: "{\"type\":\"odd\"}".into(),
	};
	act(&mut record, odd(""), 3);
	assert_eq!(last(&record).title, "{\"type\":\"odd\"}");
	act(&mut record, odd("odd"), 4);
	let raw = last(&record);
	assert_eq!(
		(raw.label.as_str(), raw.title.as_str(), raw.status, raw.ended),
		("raw", "odd", Status::Done, Some(4))
	);
	assert_eq!(body(raw), &Body::Data("{\"type\":\"odd\"}".into()));
	record.notice("Rate limited. Retrying.", 9);
	let notice = last(&record);
	assert_eq!(
		(notice.label.as_str(), notice.title.as_str(), notice.status),
		("notice", "Rate limited. Retrying.", Status::Done)
	);
}

#[test]
fn a_subagents_steps_are_kept_in_order_and_their_ends_pair_by_key() {
	let mut record = record();
	act(
		&mut record,
		begin(
			"task",
			Tool::Other {
				name: "Task".into(),
				input: "{}".into(),
			},
		),
		1,
	);
	record.step(Step::of(begin("inner", run("ls"))).within(Some("task")), false, 2);
	record.step(Step::of(end("inner", false, "ok")).within(Some("task")), false, 3);
	act(&mut record, end("task", false, "done"), 4);
	assert_eq!(words(&record), ["asked", "tool", "run"]);
	assert!(
		entries(&record)
			.iter()
			.all(|e| e.status.settled() || e.label.as_str() == "asked" || e.id.0 == 1)
	);
	assert_eq!(entries(&record)[1].status, Status::Done);
	assert_eq!(record.unplaced(), &Unplaced::default());
}

#[test]
fn a_key_too_long_to_pair_opens_its_entry_and_is_counted() {
	let mut record = record();
	let key = "k".repeat(tools::MAX_KEY_BYTES + 1);
	act(&mut record, begin(&key, run("ls")), 1);
	act(&mut record, end(&key, false, "ok"), 2);
	assert_eq!((record.unplaced().long_key, record.unplaced().unknown_end), (1, 1));
	assert_eq!(last(&record).status, Status::Active);
	record.close(Ending::Done, 3);
	assert_eq!(last(&record).status, Status::Done);
}

#[test]
fn a_key_begun_twice_is_counted_and_the_latest_wins() {
	let mut record = record();
	act(&mut record, begin("a", run("one")), 1);
	act(&mut record, begin("a", run("two")), 2);
	act(&mut record, end("a", false, "r"), 3);
	assert_eq!(record.unplaced().repeated_begin, 1);
	assert_eq!(
		(entries(&record)[1].status, entries(&record)[2].status),
		(Status::Active, Status::Done)
	);
}

#[test]
fn the_key_table_is_bounded_by_the_entries_a_transcript_holds() {
	let mut record = record();
	for at in 0..(MAX_ENTRIES * 2) {
		act(&mut record, begin(&format!("k{at}"), run("ls")), at as u64);
		act(&mut record, end(&format!("k{at}"), false, ""), at as u64);
	}
	assert!(record.keys.len() <= MAX_ENTRIES);
	assert_eq!(record.unplaced().unknown_end, 0);
	assert_eq!(replayed(&record.take()), *record.transcript());
}

/// A transcript forgets a settled entry first, so the checklist goes only
/// when every entry before the newest is still open.
#[test]
fn a_checklist_the_transcript_no_longer_holds_opens_again() {
	let mut record = record();
	let plan = |key: &str| Act::Plan {
		key: Some(key.into()),
		items: vec![item("x", ItemState::Active)],
	};
	act(&mut record, plan("first"), 1);
	for at in 0..rooms_application::live::transcript::MAX_ENTRIES as u64 + 2 {
		act(&mut record, begin(&format!("k{at}"), run("sleep")), at + 2);
	}
	assert!(!words(&record).contains(&"plan"));
	act(&mut record, plan("second"), 999);
	assert_eq!(
		(last(&record).label.as_str(), last(&record).status),
		("plan", Status::Active)
	);
	assert_eq!(record.unplaced(), &Unplaced::default());
}
