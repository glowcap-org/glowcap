//! The transcript kind's words and bounds for the page's schema, and two
//! states a follower holds, made by the kind's own code.
use super::tuple;
use rooms_application::{
	live::{
		Control, Controls, Depth, Detail, Follow, Held, Linked, Live, Share,
		following::Stopped,
		plain::MAX_TITLE_BYTES,
		transcript::{
			self, Answer, Body, Change, Content, Ending, Entry, EntryId, Head, Item, ItemState, Progress, Request,
			Status, Transcript, Voice,
		},
	},
	room::line_ref::LineRef,
	word::Word,
};
use serde_json::json;
use std::fmt::Write;

/// The words and bounds, as lines of `application_data.ts`.
pub fn words(text: &mut String) {
	let _ = writeln!(text, "export const TRANSCRIPT_KIND = {};", json!(transcript::KIND));
	let _ = writeln!(text, "export const TRANSCRIPT_STOP_VERB = {};", json!(transcript::STOP));
	let _ = writeln!(
		text,
		"export const TRANSCRIPT_ANSWER_VERB = {};",
		json!(transcript::ANSWER)
	);
	let _ = writeln!(
		text,
		"export const TRANSCRIPT_DECLINE_VERB = {};",
		json!(transcript::DECLINE)
	);
	for (name, value) in [
		("TRANSCRIPT_MAX_ENTRIES", transcript::MAX_ENTRIES),
		("TRANSCRIPT_MAX_ROOM_ASKERS", transcript::MAX_ROOM_ASKERS),
		("TRANSCRIPT_MAX_BODY_BYTES", transcript::MAX_BODY_BYTES),
		("TRANSCRIPT_MAX_TITLE_BYTES", MAX_TITLE_BYTES),
		("TRANSCRIPT_MAX_PRODUCER_BYTES", transcript::MAX_PRODUCER_BYTES),
		("TRANSCRIPT_MAX_PATH_BYTES", transcript::MAX_PATH_BYTES),
		("TRANSCRIPT_MAX_ITEMS", transcript::MAX_ITEMS),
		("TRANSCRIPT_MAX_CHOICES", transcript::MAX_CHOICES),
		("TRANSCRIPT_MAX_ANSWER_BYTES", transcript::MAX_ANSWER_BYTES),
	] {
		let _ = writeln!(text, "export const {name} = {value};");
	}
	tuple(text, "FOLLOW_DEPTHS", Depth::ALL.map(Depth::word));
	tuple(text, "FOLLOW_STOPS", Stopped::ALL.map(Stopped::word));
	tuple(
		text,
		"FOLLOW_REMEMBERED_STOPS",
		Stopped::ALL
			.into_iter()
			.filter(|stopped| stopped.remembered())
			.map(Stopped::word),
	);
	tuple(
		text,
		"FOLLOW_PASSING_STOPS",
		Stopped::ALL
			.into_iter()
			.filter(|stopped| stopped.passes())
			.map(Stopped::word),
	);
	tuple(text, "ENTRY_STATUSES", Status::ALL.map(Status::word));
	tuple(text, "ENTRY_VOICES", Voice::ALL.map(Voice::word));
	tuple(text, "ITEM_STATES", ItemState::ALL.map(ItemState::word));
	// A closed progress is an object keyed by this word, and the others are
	// bare words.
	let closed = Progress::Closed(Ending::Done);
	tuple(
		text,
		"PROGRESS_OPEN_WORDS",
		Progress::ALL
			.into_iter()
			.filter(|progress| *progress != closed)
			.map(Progress::word),
	);
	let _ = writeln!(text, "export const PROGRESS_CLOSED_WORD = {};", json!(closed.word()));
	tuple(text, "ENDING_WORDS", Ending::ALL.map(Ending::word));
}

fn word(text: &str) -> Result<Word, String> {
	Word::new(text).ok_or_else(|| format!("{text} is not a word"))
}

fn control(mark: &str, reference: u32) -> Result<Option<Control>, String> {
	Ok(Some(Control {
		word: word(mark)?,
		reference: Held(reference),
	}))
}

/// One entry of the sample, opened as it stands.
struct Opened<'a> {
	id: u32,
	label: &'a str,
	status: Status,
	outlined: bool,
	body: Body,
}

fn open(opened: Opened) -> Result<Change, String> {
	let Opened {
		id,
		label,
		status,
		outlined,
		body,
	} = opened;
	Ok(Change::Open(Box::new(Entry {
		id: EntryId(id),
		label: word(label)?,
		// The ask is a person's words, as a bot labels it.
		voice: if label == "asked" {
			Voice::Person
		} else {
			Voice::Producer
		},
		said: if label == "asked" {
			Some(LineRef::new(41, "ann", 41).map_err(|invalid| invalid.to_string())?)
		} else {
			None
		},
		title: format!("{label} {id}"),
		status,
		outlined,
		began: 1_000 * u64::from(id),
		ended: status.settled().then_some(1_000 * u64::from(id) + 400),
		content: Content::Body(body),
	})))
}

/// A transcript that holds every body form, every status, and more entries
/// than a brief follower is shown. Its last text body is trimmed.
fn built() -> Result<Transcript, String> {
	let refuse = |refusal: transcript::Refusal| format!("the sample transcript: {refusal}");
	let mut sample = Transcript::new(Head {
		title: "fix the flaky test".into(),
		producer: "builder".into(),
		progress: Progress::Working,
		stop: control("operate", 2)?,
		within: None,
		room_askers: Vec::new(),
	})
	.map_err(refuse)?;
	let choices = vec!["Yes".to_owned(), "No".to_owned()];
	let item = |text: &str, state| Item {
		text: text.into(),
		state,
	};
	let forms = [
		(
			"asked",
			Status::Done,
			false,
			Body::Text("Why does the reconnect test fail?".into()),
		),
		(
			"said",
			Status::Done,
			false,
			Body::Text("The failure is in the retry loop.".into()),
		),
		// A step's own prose, which folds under its name, in each Markdown
		// block a reader's page draws.
		(
			"thought",
			Status::Done,
			false,
			Body::Text(
				"The bound counts the first dial.\n\n- `tries = 1` dials once\n- `tries = 3` dials three times\n\n```rust\nlet tries = 3;\n```\n\n> Run the suite before pushing."
					.into(),
			),
		),
		(
			"edit",
			Status::Declined,
			false,
			Body::Diff {
				path: "src/retry.rs".into(),
				patch: "@@ -1 +1 @@\n-let tries = 1;\n+let tries = 3;\n".into(),
			},
		),
		(
			"plan",
			Status::Active,
			false,
			Body::List(vec![
				item("reproduce", ItemState::Done),
				item("fix the loop", ItemState::Active),
				item("run the suite", ItemState::Pending),
			]),
		),
		(
			"run",
			Status::Failed,
			false,
			Body::Exchange {
				input: "cargo test --workspace".into(),
				output: "test result: FAILED. 1 failed; 211 passed; 0 ignored; 0 measured; 0 filtered out; finished in 4.21s".into(),
			},
		),
		(
			"worker",
			Status::Pending,
			true,
			Body::Child(Linked {
				kind: word("terminal")?,
				reference: Held(3),
			}),
		),
		(
			"question",
			Status::Done,
			false,
			Body::Request(Request {
				prompt: "Run the whole suite?".into(),
				choices: choices.clone(),
				free_text: true,
				answer: Some(Answer {
					choice: Some(0),
					text: "Go ahead".into(),
				}),
				control: None,
			}),
		),
		(
			"question",
			Status::Active,
			true,
			Body::Request(Request {
				prompt: "Push the fix?".into(),
				choices,
				free_text: false,
				answer: None,
				control: control("operate", 4)?,
			}),
		),
		(
			"said",
			Status::Active,
			true,
			Body::Text("Pushing once you say so.".into()),
		),
		("run", Status::Active, false, Body::Data("running 212 tests".into())),
	];
	for (id, (label, status, outlined, body)) in (0..).zip(forms) {
		let opened = Opened {
			id,
			label,
			status,
			outlined,
			body,
		};
		sample.apply(open(opened)?).map_err(refuse)?;
	}
	// An outlined entry shows at every share, so its trimmed body reaches
	// the brief copy as well.
	sample.apply(Change::Trim { id: EntryId(9) }).map_err(refuse)?;
	sample.apply(Change::Progress(Progress::Waiting)).map_err(refuse)?;
	Ok(sample)
}

fn follow(detail: Detail, words: &[&str], depth: Depth) -> Result<Follow, String> {
	let controls = words.iter().map(|text| word(text)).collect::<Result<Vec<_>, _>>()?;
	Ok(Follow {
		share: Share {
			detail,
			controls: Controls::new(controls).ok_or("the sample share's control words")?,
		},
		depth,
	})
}

/// The states a follower holds, as `lib/live/transcript_sample.ts`.
pub fn samples() -> Result<String, String> {
	let sample = built()?;
	let mut text = String::from("// Generated by rooms-application/examples/browser_metadata.rs. Do not edit.\n");
	for (name, said, follow) in [
		(
			"BRIEF_OUTLINE_SAMPLE",
			"A transcript at brief depth under an outline share that includes its controls.",
			follow(Detail::Outline, &["operate"], Depth::Brief)?,
		),
		(
			"WHOLE_FULL_SAMPLE",
			"The same transcript at whole depth under a full share that includes its controls.",
			follow(Detail::Full, &["operate"], Depth::Whole)?,
		),
	] {
		let state = serde_json::to_string(&sample.shown(&follow)).map_err(|e| format!("the sample state: {e}"))?;
		let _ = writeln!(text, "/** {said} */\nexport const {name} = {};", json!(state));
	}
	Ok(text)
}
