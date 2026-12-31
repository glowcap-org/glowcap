//! Two bounded rings of recent lines per conversation. One keeps the lines
//! that did not address the bot, so a mention arrives with what was said just
//! before it. The other keeps the requests its turns held, so a later prompt
//! can list the ones that carried files, and a check-in can read them. A
//! turn's `fetch` command finds a file through either ([`fetchable`]). The
//! rings keep the id each line came with, and an id that came more than once
//! is settled as they are read ([`settle`]).
//!
//! The rings are advice for the harness. An unreadable ring is renamed to
//! `.unreadable` and the conversation starts a new one, so one damaged file
//! never stops a turn.
use super::{
	classify::{ContextLine, Seq, Trigger},
	error::Error,
	rooms::{ConversationId, Cursor},
	store::{self, Store},
};
use rooms_application::failure::Retry;
use rooms_services::session::control::Failure;
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use std::path::Path;

const DIRECTORY: &str = "context";
/// Lines kept per conversation.
pub const MAX_LINES: usize = 40;
/// Bytes kept of one line's text. A longer line keeps its beginning.
pub const MAX_TEXT_BYTES: usize = 1000;

fn name(stem: &str) -> String {
	format!("{stem}.json")
}

/// The ring of one conversation. A ring that cannot be used, because it is
/// malformed, too large, or not a regular file, is renamed to
/// `<name>.unreadable`, so its bytes stay for inspection, and an empty ring
/// takes its place. A failure that can clear, such as a full disk, is returned.
fn read<T: DeserializeOwned + Default>(store: &Store, stem: &str, directory: &str) -> Result<T, Error> {
	let name = name(stem);
	match store.read_in(directory, &name) {
		Ok(ring) => Ok(ring.unwrap_or_default()),
		Err(error) => {
			let Some(cause) = unusable(&error) else {
				return Err(error);
			};
			let directory = store.root().join(directory);
			std::fs::rename(directory.join(&name), directory.join(format!("{name}.unreadable")))
				.map_err(Error::io("moving an unreadable context ring aside"))?;
			store.log(&format!(
				"moved the unreadable context ring of {stem} aside ({cause}). It starts empty"
			));
			Ok(T::default())
		}
	}
}

/// Why a ring cannot be used as it stands, or none for a failure that can
/// clear. It leaves out an error's advice to start the bot fresh, because a
/// damaged ring costs only its own lines.
fn unusable(error: &Error) -> Option<String> {
	match error {
		_ if error.is_transient() => None,
		Error::Unreadable { reason, .. } => Some(reason.clone()),
		Error::Storage(_) => Some(error.to_string()),
		_ => None,
	}
}

/// The recent lines of one conversation, each ring's in the order they were
/// kept, in which an id names one line ([`settle`]).
#[derive(Default)]
pub struct Recent {
	/// The lines that did not address the bot.
	pub passed: Vec<ContextLine>,
	/// The requests a turn held.
	pub addressed: Vec<ContextLine>,
}

impl Recent {
	fn of(mut passed: Vec<ContextLine>, mut addressed: Vec<ContextLine>) -> Self {
		settle(&mut passed, &mut addressed);
		Self { passed, addressed }
	}
}

/// Let an id that came more than once name the newest line it came with, in
/// whichever ring that line is. The older lines keep their text and lose their
/// id and files. An id comes again because a bot's session numbers the direct
/// lines it receives from 1 each time it starts, and a room that reopens can
/// start its numbers over too.
fn settle(passed: &mut [ContextLine], addressed: &mut [ContextLine]) {
	let came: Vec<_> = passed
		.iter()
		.chain(addressed.iter())
		.filter(|line| !line.line.is_empty())
		.map(|line| (line.line.clone(), line.seq, line.event.clone()))
		.collect();
	for line in passed.iter_mut().chain(addressed) {
		let newer =
			|(id, seq, event): &(String, Seq, Cursor)| *id == line.line && *seq > line.seq && *event != line.event;
		if came.iter().any(newer) {
			line.line.clear();
			line.files.clear();
		}
	}
}

/// What a turn's prompt shows of the conversation's recent lines.
pub fn recent(store: &Store, stem: &str) -> Result<Recent, Error> {
	Ok(Recent::of(lines(store, stem)?, addressed(store, stem)?))
}

fn lines(store: &Store, stem: &str) -> Result<Vec<ContextLine>, Error> {
	read(store, stem, DIRECTORY)
}

/// The recent lines whose files a turn's command may save: the ones that did
/// not address the bot and the ones that did, up to [`MAX_LINES`] of each. A
/// command reads beside the `serve` that holds the bot directory `root`, so a
/// ring that cannot be used is refused here and stays where it is. An id names
/// its newest line when the command runs, which can be newer than the line the
/// prompt showed. The command's answer says in `name` which file was saved.
pub fn fetchable(root: &Path, stem: &str) -> Result<Vec<ContextLine>, Failure> {
	let name = name(stem);
	let passed: Option<Vec<ContextLine>> = store::read_unleased(&root.join(DIRECTORY), &name).map_err(unread)?;
	let addressed: Option<Addressed> = store::read_unleased(&root.join(ADDRESSED), &name).map_err(unread)?;
	let Recent { mut passed, addressed } = Recent::of(passed.unwrap_or_default(), addressed.unwrap_or_default().lines);
	passed.extend(addressed);
	Ok(passed)
}

/// A ring a command could not read, told to the turn's agent.
fn unread(error: Error) -> Failure {
	match unusable(&error) {
		Some(cause) => Failure::new(
			"storage",
			Retry::AfterStateChange,
			format!(
				"the bot's record of this conversation's recent lines cannot be read: {cause}. Ask for the file to be posted again"
			),
		),
		None => Failure::new("storage", Retry::Soon, error),
	}
}

pub const ADDRESSED: &str = "addressed-context";

#[derive(Default, Serialize, Deserialize)]
struct Addressed {
	lines: Vec<ContextLine>,
}

/// Booting a fresh harness for a check-in cannot recover a preceding human
/// request from its agent session, and a turn's `fetch` command finds the
/// files of an earlier request here. Record only messages a turn really holds,
/// each before the turn's agent is told it.
pub fn remember(store: &Store, conversation: &ConversationId, triggers: &[Trigger]) {
	if let Err(error) = keep_addressed(store, conversation, triggers) {
		// tolerant: a later check-in or prompt then lacks these lines, and
		// `fetch` does not find their files.
		store.log(&format!("could not keep recent requests of {conversation}: {error}"));
	}
}

fn keep_addressed(store: &Store, conversation: &ConversationId, triggers: &[Trigger]) -> Result<(), Error> {
	let Some(first) = triggers.first() else {
		return Ok(());
	};
	let stem = store::data_stem(conversation, first.scope.as_ref());
	let ring = addressed(store, &stem)?;
	let lines = merge(ring.clone(), triggers.iter().map(ContextLine::from).collect());
	if lines == ring {
		return Ok(());
	}
	store.write_in(ADDRESSED, &name(&stem), &Addressed { lines })
}

/// The recent lines a turn of the conversation held as requests.
fn addressed(store: &Store, stem: &str) -> Result<Vec<ContextLine>, Error> {
	let addressed: Addressed = read(store, stem, ADDRESSED)?;
	Ok(addressed.lines)
}

/// What a check-in's prompt shows, which names no line and no file.
pub fn check_in(store: &Store, stem: &str) -> Result<Vec<ContextLine>, Error> {
	let mut recent = addressed(store, stem)?;
	recent.extend(lines(store, stem)?.into_iter().filter(|line| line.ambient));
	recent.sort_by_key(|line| line.seq);
	recent.drain(..recent.len().saturating_sub(MAX_LINES));
	Ok(recent)
}

/// The words a prompt keeps of a line, marked when they are not all of it.
pub fn clipped(mut text: String) -> String {
	if text.len() > MAX_TEXT_BYTES {
		text.truncate(text.floor_char_boundary(MAX_TEXT_BYTES));
		text.push_str(" [cut]");
	}
	text
}

fn bounded(line: ContextLine) -> ContextLine {
	ContextLine {
		text: clipped(line.text),
		..line
	}
}

/// Merge `incoming` into the ring. A line whose event the ring already holds
/// is a replay and is dropped. So is a line older than everything kept, which
/// is a replay of a line the ring has already let go.
fn merge(mut ring: Vec<ContextLine>, incoming: Vec<ContextLine>) -> Vec<ContextLine> {
	for line in incoming {
		let held = ring.iter().any(|kept| kept.event == line.event);
		let older = ring.first().is_some_and(|oldest| line.seq < oldest.seq);
		if !held && !older {
			ring.push(bounded(line));
		}
	}
	let excess = ring.len().saturating_sub(MAX_LINES);
	ring.drain(..excess);
	ring
}

pub fn append(store: &Store, stem: &str, incoming: Vec<ContextLine>) -> Result<(), Error> {
	let ring = lines(store, stem)?;
	let merged = merge(ring.clone(), incoming);
	if merged == ring {
		return Ok(());
	}
	store.write_in(DIRECTORY, &name(stem), &merged)
}

#[cfg(test)]
mod tests {
	use super::*;
	use rooms_testing::scratch::Scratch;

	fn line(seq: u64, text: &str) -> ContextLine {
		ContextLine {
			ambient: true,
			seq: Seq(seq),
			event: Cursor::new(format!("e{seq:x}")).unwrap(),
			line: String::new(),
			from: Some("ann".into()),
			text: text.into(),
			files: Vec::new(),
		}
	}

	#[test]
	fn check_ins_read_only_admitted_requests_and_visible_context() {
		let dir = Scratch::create("check-in-context");
		let store = Store::open(&dir).unwrap();
		let here = ConversationId::new("here");
		let other = ConversationId::new("other");
		let asked = |i: u64, text: &str| Trigger {
			thread: Default::default(),
			opening_until: None,
			scope: None,
			seq: Seq(i),
			event: Cursor::new(format!("req{i}")).unwrap(),
			line: format!("l{i}"),
			said: None,
			from: None,
			text: text.into(),
			files: vec![],
		};
		let accepted = [asked(2, "the due date is Friday")];
		let mut declined = line(3, "skipped request");
		declined.ambient = false;
		append(&store, here.as_str(), vec![line(1, "ambient"), declined]).unwrap();
		remember(&store, &here, &accepted);
		remember(&store, &here, &accepted);
		remember(&store, &other, &[asked(4, "another room")]);
		let texts = |rows: Vec<ContextLine>| rows.into_iter().map(|row| row.text).collect::<Vec<_>>();
		assert_eq!(
			texts(check_in(&store, here.as_str()).unwrap()),
			["ambient", "the due date is Friday"]
		);
		assert_eq!(
			texts(lines(&store, here.as_str()).unwrap()),
			["ambient", "skipped request"]
		);
		assert_eq!(texts(check_in(&store, other.as_str()).unwrap()), ["another room"]);
		store.forget_conversation(&here).unwrap();
		assert!(check_in(&store, here.as_str()).unwrap().is_empty());
	}

	/// A full ring of the widest lines a session admits, each with the most
	/// files a line carries, reads back whole from both of its places.
	#[test]
	fn a_full_ring_of_the_widest_files_reads_back() {
		use crate::ledger::size::{widest, widest_trigger};
		use rooms_application::room::line::MAX_MESSAGE_FILES;
		let dir = Scratch::create("bot-context-widest");
		let store = Store::open(&dir).unwrap();
		let conversation = ConversationId::new("c1");
		// Each event is one of its own, as wide as every other.
		let event = |at: usize| {
			let mut event = widest(Cursor::MAX_BYTES);
			event.replace_range(at..=at, "\u{2}");
			Cursor::new(event).unwrap()
		};
		let triggers = (0..MAX_LINES)
			.rev()
			.map(|at| Trigger {
				event: event(at),
				..widest_trigger(at as u64)
			})
			.collect::<Vec<_>>();
		remember(&store, &conversation, &triggers);
		let rows = check_in(&store, conversation.as_str()).unwrap();
		append(&store, conversation.as_str(), rows.clone()).unwrap();
		assert_eq!(lines(&store, conversation.as_str()).unwrap(), rows);
		assert_eq!(rows.len(), MAX_LINES);
		assert!(rows.iter().all(|row| row.files.len() == MAX_MESSAGE_FILES));
	}

	/// A direct line whose id and files are `id`'s and `file`'s.
	fn filed(seq: u64, id: &str, file: &str) -> ContextLine {
		ContextLine {
			line: id.into(),
			from: None,
			files: vec![crate::rooms::Attachment {
				token: file.into(),
				index: 0,
				name: file.into(),
				mime: "application/pdf".into(),
				size: 1,
				width: 0,
				height: 0,
			}],
			..line(seq, file)
		}
	}

	#[test]
	fn an_id_that_came_more_than_once_names_its_newest_line() {
		// Each ring's lines, and what every line names once settled.
		type Lines<'a> = &'a [(u64, &'a str)];
		let cases: [(Lines, Lines, &[&str]); 5] = [
			(&[(1, "7"), (2, "8"), (3, "7")], &[], &["", "8", "7"]),
			(&[], &[(1, "7"), (3, "7")], &["", "7"]),
			(&[(1, "7")], &[(2, "7")], &["", "7"]),
			(&[(2, "7")], &[(1, "7")], &["7", ""]),
			(&[(1, "7"), (3, "7")], &[(2, "7"), (4, "8")], &["", "7", "", "8"]),
		];
		for (passed, addressed, names) in cases {
			let ring = |lines: Lines| lines.iter().map(|&(seq, id)| filed(seq, id, "a.pdf")).collect();
			let Recent { passed, addressed } = Recent::of(ring(passed), ring(addressed));
			let lines = [passed, addressed].concat();
			assert_eq!(lines.iter().map(|line| line.line.as_str()).collect::<Vec<_>>(), names);
			for line in &lines {
				assert_eq!(line.files.is_empty(), line.line.is_empty(), "{line:?}");
				assert_eq!(line.text, "a.pdf");
			}
		}
	}

	/// Lines without an id share nothing, and one event in both rings is one
	/// line.
	#[test]
	fn a_line_that_shares_no_id_with_another_keeps_its_files() {
		let mut again = filed(3, "7", "a.pdf");
		again.event = filed(1, "7", "a.pdf").event;
		let rings = [
			vec![filed(1, "7", "a.pdf"), filed(2, "", "b.pdf")],
			vec![again, filed(4, "", "c.pdf")],
		];
		let Recent { passed, addressed } = Recent::of(rings[0].clone(), rings[1].clone());
		assert_eq!([passed, addressed], rings);
	}

	#[test]
	fn a_line_stored_without_its_id_and_files_still_reads() {
		let dir = Scratch::create("bot-context-earlier-form");
		let store = Store::open(&dir).unwrap();
		let directory = store.root().join(DIRECTORY);
		std::fs::create_dir_all(&directory).unwrap();
		std::fs::write(
			directory.join("c1.json"),
			r#"[{"ambient":true,"seq":1,"event":"e1","from":"ann","text":"a"}]"#,
		)
		.unwrap();
		assert_eq!(lines(&store, "c1").unwrap(), [line(1, "a")]);
		assert_eq!(fetchable(store.root(), "c1").unwrap(), [line(1, "a")]);
	}

	#[test]
	fn the_ring_keeps_only_the_newest_lines() {
		let incoming = (1..=(MAX_LINES as u64 + 10)).map(|seq| line(seq, "x")).collect();
		let ring = merge(Vec::new(), incoming);
		assert_eq!(ring.len(), MAX_LINES);
		assert_eq!(ring[0].seq, Seq(11));
	}

	#[test]
	fn a_replayed_line_is_recognized_by_its_event_not_its_number() {
		let ring = merge(Vec::new(), vec![line(1, "a"), line(2, "b")]);
		// A replay after a restart may number the same event differently.
		let mut replayed = line(2, "b");
		replayed.seq = Seq(7);
		let again = merge(ring.clone(), vec![replayed, line(3, "c")]);
		assert_eq!(
			again.iter().map(|l| l.text.as_str()).collect::<Vec<_>>(),
			["a", "b", "c"]
		);
	}

	#[test]
	fn a_long_line_is_cut_on_a_character_boundary() {
		let ring = merge(Vec::new(), vec![line(1, &"é".repeat(MAX_TEXT_BYTES))]);
		assert!(ring[0].text.ends_with(" [cut]"));
		assert!(ring[0].text.len() <= MAX_TEXT_BYTES + 6);
	}

	/// A turn's command leaves a damaged ring in place and says what to ask
	/// for. Starting the bot fresh is no advice for its agent.
	#[test]
	fn a_damaged_ring_is_told_to_a_command_as_a_file_to_post_again() {
		let dir = Scratch::create("bot-context-damaged");
		let store = Store::open(&dir).unwrap();
		for directory in [DIRECTORY, ADDRESSED] {
			let ring = store.root().join(directory).join("c1.json");
			std::fs::create_dir_all(ring.parent().unwrap()).unwrap();
			std::fs::write(&ring, "").unwrap();
			let told = fetchable(store.root(), "c1").unwrap_err().message;
			assert!(
				told.starts_with("the bot's record of this conversation's recent lines cannot be read: EOF")
					&& told.ends_with(". Ask for the file to be posted again"),
				"{told}"
			);
			assert!(!told.contains("start fresh"), "{told}");
			std::fs::remove_file(&ring).unwrap();
		}
	}

	#[test]
	fn an_oversized_ring_is_moved_aside_too() {
		let dir = Scratch::create("bot-context-big");
		let store = Store::open(&dir).unwrap();
		let conversation = ConversationId::new("c1");
		let directory = store.root().join(DIRECTORY);
		std::fs::create_dir_all(&directory).unwrap();
		std::fs::write(directory.join("c1.json"), vec![b' '; 4 * 1024 * 1024 + 1]).unwrap();
		assert_eq!(lines(&store, conversation.as_str()).unwrap(), Vec::new());
		assert!(directory.join("c1.json.unreadable").exists());
	}

	#[test]
	fn an_unreadable_ring_is_moved_aside_and_starts_empty() {
		let dir = Scratch::create("bot-context");
		let store = Store::open(&dir).unwrap();
		let conversation = ConversationId::new("c1");
		let directory = store.root().join(DIRECTORY);
		std::fs::create_dir_all(&directory).unwrap();
		std::fs::write(directory.join("c1.json"), "{").unwrap();
		assert_eq!(lines(&store, conversation.as_str()).unwrap(), Vec::new());
		assert_eq!(
			std::fs::read_to_string(directory.join("c1.json.unreadable")).unwrap(),
			"{"
		);
		append(&store, conversation.as_str(), vec![line(1, "a")]).unwrap();
		assert_eq!(lines(&store, conversation.as_str()).unwrap().len(), 1);
	}
}
