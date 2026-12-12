//! Recorded harness sessions, read the way a turn reads them and into a
//! record. A Pi recording reads through the bot's own adapter and its client,
//! and every other through its harness's reading. Each recording has a transcript beside it, and one for each
//! subagent's transcript opened under it, so a change to how a reader sees a
//! turn shows as a change to a file a person reads. Set
//! `GLOWCAP_ROOMS_BOT_BLESS` to write the files from the code.
use super::*;
use crate::bot::harness::{self, Extensions, Permission, Signal, Stdin, Turn};
use std::{
	collections::BTreeMap,
	path::{Path, PathBuf},
};

const DIRECTORY: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/bot_harness");

/// The harnesses whose recordings each have a transcript.
const HARNESSES: [&str; 3] = ["claude", "codex", "pi"];

struct Session {
	harness: &'static str,
	name: &'static str,
	lines: &'static str,
	/// What the person asked. The recordings do not hold it.
	asked: &'static str,
	/// How the turn ended, when the bot ended it and the recording cannot say.
	ended: Option<Ending>,
}

macro_rules! session {
	($harness:literal, $name:literal, $asked:literal) => {
		session!($harness, $name, $asked, None)
	};
	($harness:literal, $name:literal, $asked:literal, $ended:expr) => {
		Session {
			harness: $harness,
			name: $name,
			lines: include_str!(concat!(
				"../../../../../tests/bot_harness/",
				$harness,
				"/",
				$name,
				".jsonl"
			)),
			asked: $asked,
			ended: $ended,
		}
	};
}

const SESSIONS: &[Session] = &[
	session!("claude", "denied", "List the root directory."),
	session!("claude", "denied-settings", "Write a project settings file."),
	session!("claude", "fail-auth", "Say pong."),
	session!("claude", "fail-model", "Say pong."),
	session!("claude", "fail-resume", "Say pong."),
	session!("claude", "first", "Say pong and remember a word."),
	session!("claude", "home-dotdot", "Write a note outside the home."),
	session!("claude", "home", "Write a note in the home and one outside it."),
	session!("claude", "steered", "Wait four seconds, then say finished."),
	session!(
		"claude",
		"subagent",
		"Make a file, edit it, run a command that fails, and have a subagent read it back."
	),
	session!("claude", "resume", "What was the word?"),
	session!("codex", "denied", "Write a file in the workspace and one outside it."),
	session!("codex", "fail-credits", "Say pong."),
	session!("codex", "fail-model", "Say pong."),
	session!("codex", "first", "Say pong and remember a word."),
	session!("codex", "full", "Write hello to a file, read it back, and say done."),
	session!("codex", "killed", "Run sleep 417.", Some(Ending::Stopped)),
	session!("codex", "new-thread", "Hello."),
	session!("codex", "resume", "What was the word?"),
	session!("pi", "denied", "Run a command, then say done."),
	session!("pi", "extension", "/ask"),
	session!("pi", "fail-endpoint", "Say pong."),
	session!("pi", "fail-oauth", "Say pong."),
	session!("pi", "first", "Say pong and remember a word."),
	session!("pi", "refused", "Say hello."),
	session!("pi", "resume", "What was the word?"),
	session!("pi", "steered", "Wait four seconds, then say finished."),
];

/// The transcript a turn reads as, and each subagent's under it by number:
/// each line one second after the last, as the next step will give times.
fn transcripts(session: &Session) -> (Transcript, BTreeMap<u32, Transcript>) {
	let Session { harness, asked, .. } = *session;
	let adapter = harness::lookup(harness, Path::new("/glowcap")).unwrap();
	let places = Places {
		workdir: "<WORKDIR>".into(),
		home: "<HOME>".into(),
		inbox: None,
	};
	let mut record = Record::new(TITLE, harness, (asked, None), places, Vec::new()).unwrap();
	let mut ending = session.ended.unwrap_or(Ending::Done);
	for (signals, at) in read(session, adapter.as_ref())
		.into_iter()
		.zip((1000u64..).step_by(1000))
	{
		for signal in signals {
			match signal {
				Signal::Step(step) => record.step(step, adapter.text_is_delta(), at),
				Signal::Failure(..) | Signal::ResumeMissing { .. } => ending = Ending::Failed,
				Signal::Session(_)
				| Signal::Final(_)
				| Signal::Taken(_)
				| Signal::Answered(_)
				| Signal::Thread(_)
				| Signal::SetAnswer { .. } => {}
			}
		}
	}
	record.close(ending, 1_000_000);
	assert_eq!(record.unplaced(), &Unplaced::default(), "{asked}");
	let handed = record.take();
	assert_eq!(replayed_as(harness, &handed), *record.transcript());
	(record.transcript().clone(), replayed_under(&handed))
}

/// The signals of each recorded line, as a turn reads them.
fn read(session: &Session, adapter: &dyn harness::Harness) -> Vec<Vec<Signal>> {
	if session.harness != "pi" {
		return session.lines.lines().map(|line| adapter.read(line)).collect();
	}
	let turn = Turn {
		prompt: session.asked,
		system: "be brief",
		session: None,
		workdir: Path::new("/w"),
		home: Path::new("/w/home"),
		inbox: None,
		state: Path::new("/w/state"),
		model: None,
		permission: Permission::Full,
		extensions: Extensions::None,
	};
	let Stdin::Thread { prompt, mut thread } = adapter.invocation(&turn).stdin else {
		panic!("a Pi turn holds a thread");
	};
	crate::bot::adapter::replay::replay(thread.as_mut(), &prompt, session.lines)
}

/// The file a transcript of `session` is committed in: the turn's, or the
/// subagent's opened under it at `number`.
fn expected(session: &Session, number: Option<u32>) -> PathBuf {
	let Session { harness, name, .. } = session;
	let under = number.map(|number| format!(".under-{number}")).unwrap_or_default();
	Path::new(DIRECTORY).join(format!("{harness}/{name}{under}.transcript.json"))
}

#[test]
fn every_recording_has_its_session_listed() {
	for harness in HARNESSES {
		let mut names: Vec<String> = files(harness)
			.into_iter()
			.filter_map(|name| name.strip_suffix(".jsonl").map(str::to_owned))
			.collect();
		names.sort();
		let listed = SESSIONS.iter().filter(|session| session.harness == harness);
		let mut listed: Vec<_> = listed.map(|session| session.name.to_owned()).collect();
		listed.sort();
		assert_eq!(names, listed, "{harness}");
	}
}

#[test]
fn a_recorded_session_reads_as_its_committed_transcript() {
	let bless = std::env::var_os("GLOWCAP_ROOMS_BOT_BLESS").is_some();
	let mut written = Vec::new();
	for session in SESSIONS {
		let (own, under) = transcripts(session);
		let each = std::iter::once((None, own)).chain(under.into_iter().map(|(number, state)| (Some(number), state)));
		for (number, transcript) in each {
			let mut json = serde_json::to_string_pretty(&transcript).unwrap();
			json.push('\n');
			let path = expected(session, number);
			if bless {
				std::fs::write(&path, &json).unwrap();
			}
			let committed = std::fs::read_to_string(&path).unwrap_or_default();
			assert!(
				committed == json,
				"{} is stale: rerun with GLOWCAP_ROOMS_BOT_BLESS=1 and read the diff",
				path.display()
			);
			written.push(path);
		}
	}
	for harness in HARNESSES {
		for name in files(harness).iter().filter(|name| name.ends_with(".transcript.json")) {
			let path = Path::new(DIRECTORY).join(harness).join(name);
			assert!(
				written.contains(&path),
				"{} is no recording's: delete it",
				path.display()
			);
		}
	}
}

fn files(harness: &str) -> Vec<String> {
	std::fs::read_dir(Path::new(DIRECTORY).join(harness))
		.unwrap()
		.filter_map(|entry| entry.unwrap().file_name().into_string().ok())
		.collect()
}
