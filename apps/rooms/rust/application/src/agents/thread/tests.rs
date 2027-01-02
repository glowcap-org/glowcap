//! The thread kind's rules and its laws under generated changes.
use super::*;
use crate::{
	live::{
		Linked,
		fixtures::{self, controls},
		laws::{self, Dice},
		transcript,
	},
	room::{line_ref::LineRef, subject::MAX_LINK},
};
use alloc::{format, vec, vec::Vec};

fn control(reference: u32) -> Option<Control> {
	fixtures::control("operate", reference)
}
fn thread() -> Thread {
	Thread::new("Claude Code".into(), control(1)).unwrap()
}
fn choice(value: &str) -> Choice {
	Choice {
		value: value.into(),
		name: value.into(),
		group: None,
	}
}
fn model(current: &str) -> Setting {
	Setting {
		id: "model".into(),
		name: "Model".into(),
		value: Value::Choice {
			current: current.into(),
			choices: vec![choice("opus"), choice("sonnet")],
		},
	}
}
fn turn(reference: u32) -> Turn {
	Turn {
		transcript: Linked {
			kind: fixtures::word(transcript::KIND),
			reference: crate::live::Held(reference),
		},
		asked: Asked::Lines { lines: Vec::new() },
		line: None,
		act_link: None,
	}
}

fn said(id: u64, from: &str) -> LineRef {
	LineRef::new(id, from, 1_000 + id).unwrap()
}

/// A line turn's lines: `count` of them, each said by a sender as wide as a
/// name may be.
fn lines(count: usize) -> Asked {
	let wide = "\u{4e2d}".repeat(crate::room::inbox::MAX_NICK - 1);
	Asked::Lines {
		lines: (0..count)
			.map(|at| said(at as u64 + 1, &format!("{at}{wide}")))
			.collect(),
	}
}
fn command(name: &str) -> Command {
	Command {
		name: name.into(),
		description: format!("run {name}"),
		hint: None,
	}
}

#[test]
fn a_thread_keeps_what_its_harness_reports_and_takes_a_setting_it_offers() {
	let mut thread = thread();
	let think = Setting {
		id: "think".into(),
		name: "Thinking".into(),
		value: Value::Toggle(false),
	};
	thread.apply(Change::Settings(vec![model("opus"), think])).unwrap();
	thread.apply(Change::Commands(vec![command("review")])).unwrap();
	thread
		.apply(Change::Context(Some(Context {
			used: 1200,
			size: 200_000,
		})))
		.unwrap();
	assert_eq!(thread.settings()[0], model("opus"));
	assert_eq!(thread.commands(), &[command("review")]);
	assert_eq!(
		thread.context(),
		Some(Context {
			used: 1200,
			size: 200_000
		})
	);

	let set = |id: &str, value: SetValue| Set { id: id.into(), value };
	assert!(thread.takes(&set("model", SetValue::Choice("sonnet".into()))));
	assert!(thread.takes(&set("think", SetValue::Toggle(true))));
	assert!(!thread.takes(&set("model", SetValue::Choice("haiku".into()))));
	assert!(!thread.takes(&set("model", SetValue::Toggle(true))));
	assert!(!thread.takes(&set("mode", SetValue::Choice("plan".into()))));

	thread.apply(Change::End(Status::Closed)).unwrap();
	assert_eq!((thread.status(), thread.control()), (Status::Closed, None));
	assert_eq!(thread.clone().apply(Change::Commands(Vec::new())), Err(Refusal::Ended));
	assert_eq!(thread.lost(), None);
}

#[test]
fn a_thread_keeps_context_counts_exact_for_json_readers() {
	let limit = (1 << 53) - 1;
	let mut thread = thread();
	thread
		.apply(Change::Context(Some(Context { used: 0, size: limit })))
		.unwrap();
	for context in [
		Context {
			used: limit + 1,
			size: limit,
		},
		Context {
			used: 0,
			size: limit + 1,
		},
	] {
		assert_eq!(thread.apply(Change::Context(Some(context))), Err(Refusal::Size));
		let snapshot = Thread {
			context: Some(context),
			..thread.clone()
		};
		assert_eq!(snapshot.check(), Err(Refusal::Size));
	}
	assert_eq!(thread.context(), Some(Context { used: 0, size: limit }));
}

#[test]
fn a_brief_thread_keeps_only_the_summary() {
	let mut thread = thread();
	for change in [
		Change::Settings(vec![model("opus")]),
		Change::Commands(vec![command("review")]),
		Change::Turn(turn(2)),
		Change::Context(Some(Context {
			used: 1200,
			size: 200_000,
		})),
		Change::Word(WORD.into()),
	] {
		thread.apply(change).unwrap();
	}
	for follow in laws::follows(&[controls(&["operate"])]) {
		let shown = thread.shown(&follow);
		if follow.depth == Depth::Whole {
			assert_eq!(shown, thread);
		} else {
			assert_eq!(shown.harness(), thread.harness());
			assert_eq!(shown.context(), thread.context());
			assert_eq!(shown.word(), thread.word());
			assert_eq!(shown.status(), thread.status());
			assert!(shown.settings().is_empty());
			assert!(shown.commands().is_empty());
			assert!(shown.turns().is_empty());
			assert!(shown.control().is_none());
		}
	}
}

#[test]
fn a_thread_refuses_what_it_cannot_hold() {
	let thread = thread();
	let mut twice = vec![model("opus"), model("opus")];
	let stray = model("haiku");
	let mut many = vec![model("opus")];
	for at in 1..=MAX_SETTINGS {
		let mut setting = model("opus");
		setting.id = format!("model-{at}");
		many.push(setting);
	}
	let blank = Command {
		name: " ".into(),
		..command("x")
	};
	let long = Command {
		hint: Some("h".repeat(MAX_HINT_BYTES + 1)),
		..command("x")
	};
	for (change, refusal) in [
		(Change::Settings(core::mem::take(&mut twice)), Refusal::Setting),
		(Change::Settings(vec![stray]), Refusal::Setting),
		(Change::Settings(many), Refusal::Size),
		(Change::Commands(vec![command("x"); MAX_COMMANDS + 1]), Refusal::Size),
		(Change::Commands(vec![blank]), Refusal::Size),
		(Change::Commands(vec![command("two\nlines")]), Refusal::Text),
		(Change::Commands(vec![long]), Refusal::Size),
		(Change::End(Status::Open), Refusal::Open),
	] {
		assert_eq!(thread.clone().apply(change.clone()), Err(refusal), "{change:?}");
		assert_eq!(thread.fit(&change), Err(refusal), "{change:?}");
	}
	assert_eq!(Thread::new(String::new(), None), Err(Refusal::Size));
}

#[test]
fn a_thread_lists_its_turns_newest_last_and_lets_the_oldest_go() {
	let mut thread = thread();
	for reference in 2..2 + MAX_TURNS as u32 {
		thread.apply(Change::Turn(turn(reference))).unwrap();
	}
	thread.apply(Change::Turn(turn(100))).unwrap();
	let listed: Vec<u32> = thread.turns().iter().map(|turn| turn.transcript.reference.0).collect();
	assert_eq!(listed.len(), MAX_TURNS);
	assert_eq!((listed[0], listed[MAX_TURNS - 1]), (3, 100));
	let mut numbers = Numbers::default();
	thread.held(&mut numbers);
	assert_eq!(
		numbers.linked,
		listed.iter().copied().map(crate::live::Held).collect::<Vec<_>>()
	);
	let terminal = Turn {
		transcript: Linked {
			kind: fixtures::word("terminal"),
			..turn(200).transcript
		},
		asked: Asked::Lines { lines: Vec::new() },
		line: None,
		act_link: None,
	};
	for change in [Change::Turn(turn(100)), Change::Turn(terminal)] {
		assert_eq!(thread.clone().apply(change.clone()), Err(Refusal::Turn), "{change:?}");
	}
}

const WORD: &str = "0123456789abcdef0123456789abcdef";

#[test]
fn a_thread_names_the_room_thread_word_it_answers_in() {
	let mut thread = thread();
	assert_eq!(thread.word(), None);
	assert_eq!(thread.apply(Change::Word("not a word".into())), Err(Refusal::Word));
	assert_eq!(thread.apply(Change::Word(WORD.into())), Ok(()));
	assert_eq!(thread.word(), Some(WORD));
	assert_eq!(thread.apply(Change::End(Status::Closed)), Ok(()));
	assert_eq!(thread.apply(Change::Word(WORD.into())), Err(Refusal::Ended));
}

#[test]
fn a_retried_end_keeps_a_threads_terminal_reason_and_history() {
	let terminal = [Status::Closed, Status::Lost, Status::Reset];
	for status in terminal {
		let mut thread = thread();
		thread.apply(Change::Turn(turn(100))).unwrap();
		thread.apply(Change::End(status)).unwrap();
		let archived = thread.clone();

		for repeated in terminal {
			thread.apply(Change::End(repeated)).unwrap();
		}

		assert_eq!(thread, archived);
		assert_eq!(thread.apply(Change::End(Status::Open)), Err(Refusal::Ended));
		assert_eq!(thread.apply(Change::Turn(turn(101))), Err(Refusal::Ended));
	}
}

/// Changes a harness might report, with a refused one now and then.
fn changes(seed: u64, count: usize) -> Vec<Change> {
	let mut dice = Dice::new(seed);
	let mut out = Vec::with_capacity(count);
	for _ in 0..count {
		let change = match dice.below(13) {
			0 => Change::Settings(vec![model(if dice.one_in(2) { "opus" } else { "sonnet" })]),
			1 => Change::Settings(vec![model("haiku")]),
			2 | 3 => Change::Commands((0..dice.below(6)).map(|at| command(&format!("c{at}"))).collect()),
			4 => Change::Turn(Turn {
				asked: lines(dice.below(MAX_LINES + 2)),
				..turn(10 + dice.below(24) as u32)
			}),
			5 => Change::Context(None),
			6..=7 => Change::Context(Some(Context {
				used: dice.roll() % 200_000,
				size: 200_000,
			})),
			8 | 9 => Change::Control(control(2 + dice.below(3) as u32)),
			10 => Change::Control(None),
			11 => Change::Word(if dice.one_in(4) {
				"not a word".into()
			} else {
				WORD.into()
			}),
			_ if dice.one_in(20) => Change::End(Status::Closed),
			_ => Change::End(Status::Open),
		};
		out.push(change);
	}
	out
}

#[test]
fn the_laws_hold_for_every_share_and_depth() {
	let follows = laws::follows(&[&[][..], &["operate"]].map(controls));
	let runs = (0..48).map(|seed| laws::hold(thread(), &follows, changes(seed, 200)));
	let total: laws::Tally = runs.sum();
	assert!(total.accepted > 1_000 && total.refused > 200, "{total:?}");
}

#[test]
fn a_copy_keeps_its_bounds_whatever_its_host_sends() {
	let runs = (0..6).map(|seed| laws::distrust(thread(), changes(seed, 200), seed));
	let total: laws::Tally = runs.sum();
	assert!(total.accepted > 100 && total.refused > 100, "{total:?}");
}

#[test]
fn a_turn_names_where_its_ask_came_from_and_refuses_another_word() {
	let scheduled = Turn {
		asked: Asked::Schedule,
		..turn(7)
	};
	let json = r#"{"transcript":{"kind":"transcript","reference":7},"asked":"schedule"}"#;
	assert_eq!(serde_json::to_string(&scheduled).unwrap(), json);
	assert_eq!(serde_json::from_str::<Turn>(json).unwrap(), scheduled);
	let unknown = r#"{"transcript":{"kind":"transcript","reference":7},"asked":"dream"}"#;
	assert!(serde_json::from_str::<Turn>(unknown).is_err());
}

#[test]
fn a_line_turn_names_the_lines_that_asked_it_in_the_order_they_were_said() {
	let line = |said: &[LineRef]| Turn {
		asked: Asked::Lines { lines: said.to_vec() },
		..turn(7)
	};
	let asked = line(&[said(4, "ann"), said(5, "bo"), said(6, "ANN")]);
	let json = r#"{"transcript":{"kind":"transcript","reference":7},"asked":{"lines":{"lines":[{"id":4,"from":"ann","at":1004},{"id":5,"from":"bo","at":1005},{"id":6,"from":"ANN","at":1006}]}}}"#;
	assert_eq!(serde_json::to_string(&asked).unwrap(), json);
	assert_eq!(serde_json::from_str::<Turn>(json).unwrap(), asked);
	assert_eq!(thread().apply(Change::Turn(asked.clone())), Ok(()));
}

#[test]
fn a_line_turn_names_no_line_twice_and_no_line_a_nick_refuses() {
	let line = |said: &[LineRef]| Turn {
		asked: Asked::Lines { lines: said.to_vec() },
		..turn(7)
	};
	assert_eq!(
		thread().apply(Change::Turn(line(&[said(4, "ann"), said(4, "ANN")]))),
		Err(Refusal::Turn)
	);
	assert_eq!(
		thread().apply(Change::Turn(line(&[said(4, "ann"), said(4, "bo")]))),
		Ok(()),
		"two direct authors may number a line alike"
	);
	let json = r#"{"transcript":{"kind":"transcript","reference":7},"asked":{"lines":{"lines":[{"id":4,"from":"room","at":1}]}}}"#;
	assert!(serde_json::from_str::<Turn>(json).is_err());
	let many = Turn {
		asked: lines(MAX_LINES + 1),
		..turn(7)
	};
	assert_eq!(thread().apply(Change::Turn(many)), Err(Refusal::Size));
	let widest = Turn {
		asked: lines(MAX_LINES),
		line: Some(said(9, &"\u{4e2d}".repeat(crate::room::inbox::MAX_NICK))),
		act_link: Some(format!("ocapn://{}", "x".repeat(MAX_LINK - "ocapn://".len()))),
		..turn(7)
	};
	assert_eq!(thread().apply(Change::Turn(widest)), Ok(()));
}

#[test]
fn a_turn_names_the_line_its_agent_posted_when_it_posted_one() {
	let posted = Turn {
		line: Some(said(12, "bot")),
		..turn(7)
	};
	let json = r#"{"transcript":{"kind":"transcript","reference":7},"asked":{"lines":{"lines":[]}},"line":{"id":12,"from":"bot","at":1012}}"#;
	assert_eq!(serde_json::to_string(&posted).unwrap(), json);
	assert_eq!(serde_json::from_str::<Turn>(json).unwrap(), posted);
	let without = serde_json::to_string(&turn(7)).unwrap();
	assert!(!without.contains("line\":{\"id"), "{without}");
}

#[test]
fn an_act_link_names_only_a_turn_with_a_posted_line() {
	let act_link = Some("ocapn://sample.tcp-testing-only/s/turn".into());
	assert_eq!(
		thread().apply(Change::Turn(Turn {
			act_link: act_link.clone(),
			..turn(7)
		})),
		Err(Refusal::ActLink)
	);
	let posted = Turn {
		line: Some(said(12, "bot")),
		act_link,
		..turn(7)
	};
	assert_eq!(thread().apply(Change::Turn(posted.clone())), Ok(()));
	let malformed = Turn {
		act_link: Some("https://example.com".into()),
		..posted
	};
	assert_eq!(thread().apply(Change::Turn(malformed)), Err(Refusal::ActLink));
}

#[test]
fn a_thread_offers_distinct_commands_its_prompt_reader_names() {
	let commands = [command("review"), command("go-deeper"), command("réviser")];
	assert_eq!(check_commands(&commands), Ok(()));
	for offered in &commands {
		assert_eq!(
			command_name(&format!("/{} with notes", offered.name)),
			Some(offered.name.as_str())
		);
	}
	for refused in ["two words", "two\u{2003}words", "/review", "two/words"] {
		assert_eq!(
			check_commands(&[command(refused)]),
			Err(Refusal::Command),
			"{refused:?}"
		);
	}
	assert_eq!(
		check_commands(&[command("review"), command("go-deeper"), command("review")]),
		Err(Refusal::Command)
	);
}

#[test]
fn a_line_names_the_agents_command_it_opens_with() {
	assert_eq!(command_name("/review"), Some("review"));
	assert_eq!(command_name("/review the retry loop"), Some("review"));
	assert_eq!(command_name("/review\nwith notes"), Some("review"));
	for not in ["review", "/", "/ review", "//review", "/a/b", " /review", "see /review"] {
		assert_eq!(command_name(not), None, "{not:?}");
	}
	let long = format!("/{}", "x".repeat(MAX_NAME_BYTES + 1));
	assert_eq!(
		command_name(&long),
		None,
		"a name longer than a thread holds is no command"
	);
}

#[test]
fn the_widest_change_fits_its_bound() {
	let command = |at: usize| Command {
		name: format!("{at:03}{}", "\"".repeat(MAX_NAME_BYTES - 3)),
		description: "\"".repeat(MAX_DESCRIPTION_BYTES),
		hint: Some("\"".repeat(MAX_HINT_BYTES)),
	};
	let widest = Change::Commands((0..MAX_COMMANDS).map(command).collect());
	thread().apply(widest.clone()).unwrap();
	laws::change_bound::<Thread>(&widest);
}

#[test]
fn a_setup_offer_ends_even_when_the_provider_has_no_settings() {
	for change in [
		Change::Settings(Vec::new()),
		Change::Settings(vec![model("opus")]),
		Change::End(Status::Closed),
	] {
		let mut offered = Thread::setup_offer("agent".into(), control(1)).unwrap();
		assert_eq!(offered.apply(Change::Word(WORD.into())), Err(Refusal::Word));
		assert!(offered.setup());
		offered.apply(change).unwrap();
		assert!(!offered.setup());
	}
}
