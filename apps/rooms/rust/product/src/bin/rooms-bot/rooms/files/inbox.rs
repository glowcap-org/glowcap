//! The event rows a test appends to `inbox.jsonl`, read as the batches the
//! [`Rooms`](super::super::Rooms) seam returns.
use super::{
	Attachment, BATCH, Batch, Body, Change, ConversationId, Cursor, Files, Incoming, Kind, Line, Mentions, RoomsError,
	Sender, append, cursor, failure, position, rows,
};
use rooms_application::room::{
	act::Act,
	line_ref::LineRef,
	place::{Place, ThreadWord},
};
use serde::Deserialize;

#[derive(Deserialize)]
struct Row {
	at: u64,
	#[serde(default)]
	gap: bool,
	#[serde(default)]
	unavailable: bool,
	#[serde(default)]
	unreadable: bool,
	#[serde(default)]
	conversation: String,
	kind: Option<Kind>,
	#[serde(default)]
	notice: bool,
	sender: Option<String>,
	/// The nickname of the direct peer a line without a sender comes from.
	#[serde(default)]
	peer: Option<String>,
	/// A line its author did not number, as a direct peer that knows no line
	/// numbers sends. It has no reference.
	#[serde(default)]
	unnumbered: bool,
	#[serde(default)]
	revised: bool,
	#[serde(default)]
	text: String,
	#[serde(default)]
	files: Vec<Attachment>,
	#[serde(default)]
	mentions: Mentions,
	/// The thread a room line is in, as the word its place part carries.
	#[serde(default, rename = "in")]
	thread: Option<String>,
	#[serde(default)]
	act: Option<ActRow>,
}

/// An act a row carries: the object it names, its verb, and its body as text.
#[derive(Deserialize)]
struct ActRow {
	on: String,
	verb: String,
	#[serde(default)]
	body: String,
}

/// The nickname a direct peer's line goes by when its row names none.
const PEER: &str = "peer";

/// The reference to the line a row appends: its time numbers it, its sender
/// or direct peer names it, and an unnumbered row has none.
fn said(row: &Row) -> Option<LineRef> {
	if row.unnumbered {
		return None;
	}
	let from = match row.sender.as_deref() {
		Some("own" | "room") => return None,
		Some(name) => name,
		None => row.peer.as_deref().unwrap_or(PEER),
	};
	let author = if row.kind == Some(Kind::Room) {
		use sha2::{Digest, Sha256};
		let hash = rooms_application::fields::lower_hex(&Sha256::digest(from.as_bytes())[..15]);
		rooms_application::room::author::Author::parse(&format!("01{hash}"))
	} else {
		None
	};
	LineRef::new(row.at, from, row.at)
		.ok()
		.map(|line| line.with_author(author))
}

impl Files {
	fn incoming(row: Row) -> Option<Incoming> {
		let kind = row.kind?;
		let body = if row.notice {
			Body::Other
		} else {
			Body::Line(Box::new(Line {
				id: format!("l{}", row.at),
				said: said(&row),
				sender: match row.sender.as_deref() {
					Some("own") => Sender::Own,
					Some("room") => Sender::System,
					Some(name) => Sender::Member(name.to_owned()),
					None => Sender::Peer,
				},
				change: if row.revised { Change::Revised } else { Change::Said },
				text: row.text,
				files: row.files,
				mentions: row.mentions,
				place: row
					.thread
					.as_deref()
					.and_then(|word| ThreadWord::new(word).ok())
					.map_or(Place::Main, Place::In),
				act: row
					.act
					.and_then(|act| Act::new(&act.on, &act.verb, act.body.as_bytes()).ok()),
			}))
		};
		Some(Incoming {
			cursor: cursor(row.at),
			conversation: ConversationId::new(row.conversation),
			kind,
			body,
		})
	}

	pub(super) fn read(&self, after: &Cursor) -> Result<Batch, RoomsError> {
		if let Some(name) = self.events_fault()
			&& let Some(error) = failure(&name)
		{
			append(&self.directory.join("failed-reads"), &name)?;
			return Err(error);
		}
		let from = position(after)?;
		let mut batch = Batch {
			events: Vec::new(),
			cursor: after.clone(),
			gap: false,
			unavailable: false,
			unreadable: 0,
		};
		for row in rows::<Row>(&self.directory.join("inbox.jsonl"))? {
			if row.at <= from {
				continue;
			}
			if batch.events.len() == BATCH {
				break;
			}
			batch.cursor = cursor(row.at);
			batch.gap |= row.gap;
			batch.unavailable |= row.unavailable;
			if row.unreadable {
				batch.unreadable += 1;
				continue;
			}
			batch.events.extend(Self::incoming(row));
		}
		Ok(batch)
	}

	pub(super) fn events_fault(&self) -> Option<String> {
		let text = std::fs::read_to_string(self.directory.join("events-fault")).ok()?;
		Some(text.trim().to_owned())
	}
}
