//! The thread kind's words and bounds for the page's schema, and the states
//! a follower holds, made by the kind's own code.
use super::tuple;
use rooms_application::{
	agents::thread::{self, Asked, Change, Choice, Command, Context, Setting, Status, Thread, Turn, Value},
	live::{Control, Controls, Depth, Detail, Follow, Held, Linked, Live, Share, plain::MAX_TITLE_BYTES, transcript},
	room::line_ref::LineRef,
	word::Word,
};
use serde_json::json;
use std::fmt::Write;

/// The words and bounds, as lines of `application_data.ts`.
pub fn words(text: &mut String) -> Result<(), String> {
	let _ = writeln!(text, "export const THREAD_KIND = {};", json!(thread::KIND));
	let _ = writeln!(text, "export const THREAD_SET_VERB = {};", json!(thread::SET));
	for (name, value) in [
		("THREAD_MAX_HARNESS_BYTES", MAX_TITLE_BYTES),
		("THREAD_MAX_SETTINGS", thread::MAX_SETTINGS),
		("THREAD_MAX_CHOICES", thread::MAX_CHOICES),
		("THREAD_MAX_COMMANDS", thread::MAX_COMMANDS),
		("THREAD_MAX_TURNS", thread::MAX_TURNS),
		("THREAD_MAX_LINES", thread::MAX_LINES),
		("THREAD_MAX_NAME_BYTES", thread::MAX_NAME_BYTES),
		("THREAD_MAX_DESCRIPTION_BYTES", thread::MAX_DESCRIPTION_BYTES),
		("THREAD_MAX_HINT_BYTES", thread::MAX_HINT_BYTES),
	] {
		let _ = writeln!(text, "export const {name} = {value};");
	}
	let words = [Status::Open, Status::Closed, Status::Lost, Status::Reset]
		.into_iter()
		.map(|status| match serde_json::to_value(status) {
			Ok(serde_json::Value::String(word)) => Ok(word),
			other => Err(format!("a thread status is a word, not {other:?}")),
		})
		.collect::<Result<Vec<_>, _>>()?;
	tuple(text, "THREAD_STATUS_WORDS", words);
	// A place that carries more is the one word it is tagged with. The page
	// takes each list as the kind writes it: bare words by name, tagged words
	// by the payload each one carries.
	let (mut bare, mut tagged) = (Vec::new(), Vec::new());
	for asked in [Asked::Lines { lines: Vec::new() }, Asked::Schedule] {
		match serde_json::to_value(asked) {
			Ok(serde_json::Value::String(word)) => bare.push(word),
			Ok(serde_json::Value::Object(object)) if object.len() == 1 => {
				tagged.extend(object.into_iter().map(|(word, _)| word));
			}
			other => {
				return Err(format!(
					"a thread's asked is a word or one tagged object, not {other:?}"
				));
			}
		}
	}
	tuple(text, "THREAD_ASKED_BARE_WORDS", bare);
	tuple(text, "THREAD_ASKED_TAGGED_WORDS", tagged);
	Ok(())
}

fn operate() -> Result<Word, String> {
	Word::new("operate").ok_or_else(|| "operate is a word".to_owned())
}

/// A Claude Code thread that reported its model, a toggle, three commands,
/// and its context use, and ran two turns, then ended as `end` says.
fn built(reported: bool, end: Option<Status>) -> Result<Thread, String> {
	let refuse = |refusal: thread::Refusal| format!("the sample thread: {refusal}");
	let control = Control {
		word: operate()?,
		reference: Held(1),
	};
	let mut sample = Thread::new("Claude Code".into(), Some(control)).map_err(refuse)?;
	if reported {
		let choice = |value: &str, name: &str| Choice {
			value: value.into(),
			name: name.into(),
			group: None,
		};
		let settings = vec![
			Setting {
				id: "model".into(),
				name: "Model".into(),
				value: Value::Choice {
					current: "opus".into(),
					choices: vec![
						choice("opus", "Opus"),
						choice("sonnet", "Sonnet"),
						choice("haiku", "Haiku"),
					],
				},
			},
			Setting {
				id: "thinking".into(),
				name: "Thinking".into(),
				value: Value::Toggle(true),
			},
		];
		let command = |name: &str, description: &str, hint: Option<&str>| Command {
			name: name.into(),
			description: description.into(),
			hint: hint.map(str::to_owned),
		};
		let commands = vec![
			command(
				"compact",
				"Clear the conversation but keep a summary",
				Some("what to keep"),
			),
			command("review", "Review the current changes", None),
			command("init", "Write a guide to this codebase for the agent", None),
		];
		let transcript = Word::new(transcript::KIND).ok_or("the transcript kind is a word")?;
		let line = |id: u64, from: &str| LineRef::new(id, from, id).map_err(|invalid| invalid.to_string());
		let turn = |reference: u32, asked: Asked, line: Option<LineRef>| {
			Change::Turn(Turn {
				transcript: Linked {
					kind: transcript.clone(),
					reference: Held(reference),
				},
				asked,
				act_link: line.as_ref().map(|_| "ocapn://sample.tcp-testing-only/s/turn".into()),
				line,
			})
		};
		for change in [
			Change::Word("0123456789abcdef0123456789abcdef".into()),
			Change::Settings(settings),
			Change::Commands(commands),
			turn(
				2,
				Asked::Lines {
					lines: vec![line(41, "ann")?, line(42, "bo")?],
				},
				Some(line(43, "builder")?),
			),
			turn(3, Asked::Schedule, None),
			Change::Context(Context {
				used: 61_400,
				size: 200_000,
			}),
		] {
			sample.apply(change).map_err(refuse)?;
		}
	}
	if let Some(status) = end {
		sample.apply(Change::End(status)).map_err(refuse)?;
	}
	Ok(sample)
}

fn follow(controls: Vec<Word>) -> Result<Follow, String> {
	Ok(Follow {
		share: Share {
			detail: Detail::Full,
			controls: Controls::new(controls).ok_or("the sample share's control words")?,
		},
		depth: Depth::Whole,
	})
}

/// The states a follower holds, as `lib/live/thread_sample.ts`.
pub fn samples() -> Result<String, String> {
	let operates = follow(vec![operate()?])?;
	let watches = follow(Vec::new())?;
	let mut text = String::from("// Generated by rooms-application/examples/browser_metadata.rs. Do not edit.\n");
	for (name, said, sample, follow) in [
		(
			"THREAD_OPEN_OPERATES",
			"An open thread that reported its settings, commands, and context use, under the operator's share.",
			built(true, None)?,
			&operates,
		),
		(
			"THREAD_OPEN_WATCHES",
			"The same thread under a share that only watches, which shows it no control.",
			built(true, None)?,
			&watches,
		),
		(
			"THREAD_STARTING",
			"An open thread whose agent has reported nothing yet.",
			built(false, None)?,
			&operates,
		),
		(
			"THREAD_CLOSED",
			"A thread whose agent's process ended.",
			built(true, Some(Status::Closed))?,
			&operates,
		),
	] {
		let state = serde_json::to_string(&sample.shown(follow)).map_err(|e| format!("the sample state: {e}"))?;
		let _ = writeln!(text, "/** {said} */\nexport const {name} = {};", json!(state));
	}
	Ok(text)
}
