//! Two bounded rings of recent lines per conversation. One keeps the lines
//! that did not address the bot, so a mention arrives with what was said just
//! before it. The other keeps the requests its turns held, so a later prompt
//! can list the ones that carried files, and a check-in can read them. A
//! turn's `fetch` command finds a file through either ([`fetchable`]). A line
//! id names one line across both ([`settle`]).
//!
//! The rings are advice for the harness. An unreadable ring is renamed to
//! `.unreadable` and the conversation starts a new one, so one damaged file
//! never stops a turn.
use super::{
	classify::{ContextLine, Trigger},
	error::Error,
	rooms::ConversationId,
	store::{self, Store},
};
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
		Err(error @ (Error::Unreadable { .. } | Error::Storage(_))) if !error.is_transient() => {
			let directory = store.root().join(directory);
			std::fs::rename(directory.join(&name), directory.join(format!("{name}.unreadable")))
				.map_err(Error::io("moving an unreadable context ring aside"))?;
			// The ring is renamed to `.unreadable` here, so the fresh-start advice the error
			// carries for an operator does not apply.
			let cause = match &error {
				Error::Unreadable { reason, .. } => reason.clone(),
				other => other.to_string(),
			};
			store.log(&format!(
				"moved the unreadable context ring of {stem} aside ({cause}). It starts empty"
			));
			Ok(T::default())
		}
		Err(error) => Err(error),
	}
}

/// One of a conversation's two rings.
#[derive(Clone, Copy)]
enum Ring {
	/// The lines that did not address the bot.
	Passed,
	/// The requests the bot's turns held.
	Addressed,
}

impl Ring {
	fn other(self) -> Self {
		match self {
			Self::Passed => Self::Addressed,
			Self::Addressed => Self::Passed,
		}
	}

	fn read(self, store: &Store, stem: &str) -> Result<Vec<ContextLine>, Error> {
		match self {
			Self::Passed => read(store, stem, DIRECTORY),
			Self::Addressed => read(store, stem, ADDRESSED).map(|ring: Addressed| ring.lines),
		}
	}

	fn write(self, store: &Store, stem: &str, lines: Vec<ContextLine>) -> Result<(), Error> {
		match self {
			Self::Passed => store.write_in(DIRECTORY, &name(stem), &lines),
			Self::Addressed => store.write_in(ADDRESSED, &name(stem), &Addressed { lines }),
		}
	}

	/// Merge `incoming` into this ring, and write it when that changed it.
	fn keep(self, store: &Store, stem: &str, incoming: Vec<ContextLine>) -> Result<(), Error> {
		let ring = self.read(store, stem)?;
		let mut merged = merge(ring.clone(), incoming);
		if merged == ring {
			return Ok(());
		}
		// Only a direct line, which names no sender, needs this look at the
		// other ring. The bot's session numbers direct lines and starts over
		// with each run. A room's server numbers its lines and goes on where
		// it was after a restart. An IRC channel's numbers do start over, but
		// its lines carry no files.
		if merged.iter().any(|line| line.from.is_none()) {
			let held = self.other().read(store, stem)?;
			let mut settled = held.clone();
			for kept in &mut settled {
				for line in &mut merged {
					settle(kept, line);
				}
			}
			if settled != held {
				self.other().write(store, stem, settled)?;
			}
		}
		self.write(store, stem, merged)
	}
}

/// Let an id that two lines share name the newer one: the older keeps its text
/// and loses its id and files. So a prompt shows the id once, and `fetch`
/// finds the file the prompt showed.
fn settle(kept: &mut ContextLine, line: &mut ContextLine) {
	if line.line.is_empty() || kept.line != line.line || kept.event == line.event {
		return;
	}
	let older = if kept.seq <= line.seq { kept } else { line };
	older.line.clear();
	older.files.clear();
}

pub fn lines(store: &Store, stem: &str) -> Result<Vec<ContextLine>, Error> {
	Ring::Passed.read(store, stem)
}

/// The recent lines whose files a turn's command may save: the ones that did
/// not address the bot and the ones that did, up to [`MAX_LINES`] of each. A
/// command reads beside the `serve` that holds the bot directory `root`, so a
/// ring that cannot be used is an error here and stays where it is.
pub fn fetchable(root: &Path, stem: &str) -> Result<Vec<ContextLine>, Error> {
	let name = name(stem);
	let mut lines: Vec<ContextLine> = store::read_unleased(&root.join(DIRECTORY), &name)?.unwrap_or_default();
	let addressed: Option<Addressed> = store::read_unleased(&root.join(ADDRESSED), &name)?;
	lines.extend(addressed.unwrap_or_default().lines);
	Ok(lines)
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
	let incoming = triggers.iter().map(|t| ContextLine {
		ambient: false,
		seq: t.seq,
		event: t.event.clone(),
		line: t.line.clone(),
		from: t.from.clone(),
		text: t.text.clone(),
		files: t.files.clone(),
	});
	Ring::Addressed.keep(store, &stem, incoming.collect())
}

/// The recent lines a turn of the conversation held as requests.
pub fn addressed(store: &Store, stem: &str) -> Result<Vec<ContextLine>, Error> {
	Ring::Addressed.read(store, stem)
}

pub fn check_in(store: &Store, stem: &str) -> Result<Vec<ContextLine>, Error> {
	let mut recent = addressed(store, stem)?;
	recent.extend(lines(store, stem)?.into_iter().filter(|line| line.ambient));
	recent.sort_by_key(|line| line.seq);
	recent.drain(..recent.len().saturating_sub(MAX_LINES));
	Ok(recent)
}

fn bounded(mut line: ContextLine) -> ContextLine {
	if line.text.len() > MAX_TEXT_BYTES {
		line.text.truncate(line.text.floor_char_boundary(MAX_TEXT_BYTES));
		line.text.push_str(" [cut]");
	}
	line
}

/// Merge `incoming` into the ring. A line whose event the ring already holds
/// is a replay and is dropped. So is a line older than everything kept, which
/// is a replay of a line the ring has already let go. A line that brings an id
/// the ring holds takes it over ([`settle`]).
pub fn merge(mut ring: Vec<ContextLine>, incoming: Vec<ContextLine>) -> Vec<ContextLine> {
	for mut line in incoming {
		let held = ring.iter().any(|kept| kept.event == line.event);
		let older = ring.first().is_some_and(|oldest| line.seq < oldest.seq);
		if !held && !older {
			for kept in &mut ring {
				settle(kept, &mut line);
			}
			ring.push(bounded(line));
		}
	}
	let excess = ring.len().saturating_sub(MAX_LINES);
	ring.drain(..excess);
	ring
}

pub fn append(store: &Store, stem: &str, incoming: Vec<ContextLine>) -> Result<(), Error> {
	Ring::Passed.keep(store, stem, incoming)
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::bot::rooms::ConversationId;
	use crate::bot::{classify::Seq, rooms::Cursor};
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
		assert_eq!(
			texts(fetchable(store.root(), here.as_str()).unwrap()),
			["ambient", "skipped request", "the due date is Friday"]
		);
		store.forget_conversation(&here).unwrap();
		assert!(check_in(&store, here.as_str()).unwrap().is_empty());
	}

	/// A full ring of the widest lines a session admits, each with the most
	/// files a line carries, reads back whole from both of its places.
	#[test]
	fn a_full_ring_of_the_widest_files_reads_back() {
		use crate::bot::ledger::size::{widest, widest_trigger};
		use rooms_application::room::line::MAX_MESSAGE_FILES;
		let dir = Scratch::create("bot-context-widest");
		let store = Store::open(&dir).unwrap();
		let conversation = ConversationId::new("c1");
		// Each event and each line id is one of its own, as wide as every other.
		let own = |at: usize, mut wide: String| {
			wide.replace_range(at..=at, "\u{2}");
			wide
		};
		let triggers = (0..MAX_LINES)
			.rev()
			.map(|at| {
				let trigger = widest_trigger(at as u64);
				Trigger {
					event: Cursor::new(own(at, widest(Cursor::MAX_BYTES))).unwrap(),
					line: own(at, trigger.line),
					..trigger
				}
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
			files: vec![crate::bot::rooms::Attachment {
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

	/// Each line's id, its text, and how many files it has.
	fn named(ring: &[ContextLine]) -> Vec<(&str, &str, usize)> {
		ring.iter()
			.map(|line| (line.line.as_str(), line.text.as_str(), line.files.len()))
			.collect()
	}

	#[test]
	fn a_line_id_that_comes_again_leaves_the_older_line_its_text_alone() {
		let ring = merge(
			vec![filed(1, "3", "other.pdf"), filed(2, "4", "kept.pdf")],
			vec![filed(5, "3", "plan.pdf")],
		);
		let settled = [("", "other.pdf", 0), ("4", "kept.pdf", 1), ("3", "plan.pdf", 1)];
		assert_eq!(named(&ring), settled);
		let replayed = merge(ring.clone(), vec![filed(1, "3", "other.pdf")]);
		assert_eq!(named(&replayed), settled, "a replay took the id back");
		// Lines without an id share nothing.
		let unnamed = merge(vec![filed(1, "", "a.pdf")], vec![filed(2, "", "b.pdf")]);
		assert_eq!(named(&unnamed), [("", "a.pdf", 1), ("", "b.pdf", 1)]);
	}

	/// The newer line has the id whichever ring it is in, and whichever of the
	/// two is stored first: a request is stored only once its turn starts.
	#[test]
	fn a_direct_line_id_names_one_line_across_both_rings() {
		let dir = Scratch::create("bot-context-reused");
		let store = Store::open(&dir).unwrap();
		for (stem, first, second) in [
			("c1", Ring::Passed, (Ring::Addressed, 5)),
			("c2", Ring::Addressed, (Ring::Passed, 5)),
			("c3", Ring::Passed, (Ring::Addressed, 1)),
		] {
			let (then, seq) = second;
			first.keep(&store, stem, vec![filed(3, "3", "first.pdf")]).unwrap();
			then.keep(&store, stem, vec![filed(seq, "3", "second.pdf")]).unwrap();
			let (first, then) = (first.read(&store, stem).unwrap(), then.read(&store, stem).unwrap());
			let (older, newer) = if seq > 3 { (first, then) } else { (then, first) };
			assert_eq!((older[0].line.as_str(), older[0].files.len()), ("", 0), "{stem}");
			assert_eq!((newer[0].line.as_str(), newer[0].files.len()), ("3", 1), "{stem}");
		}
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
