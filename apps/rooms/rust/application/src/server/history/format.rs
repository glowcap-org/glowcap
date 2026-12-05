//! The form a room's kept lines take on disk: one JSON row per line, a
//! header row first when the room has an id or threads to remember, and the
//! file name a room's name encodes to. The row is the only form a history
//! directory holds, so it is portable between deployments.
use super::{Error, KeptLine, LINE_VERSION, validate_fields};
use crate::room::{
	act::Act,
	message::LineId,
	place::{Place, ThreadWord},
	threads::Threads,
};
use alloc::{
	borrow::Cow,
	string::{String, ToString},
	vec::Vec,
};

/// One persisted row in the room-history store's JSON form. The `previews`
/// key is written only when a preview was chosen, the `links` key only when
/// the line carries links, the `place` key only for a line outside the main
/// stream, and the `act` key only for an act.
#[derive(serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Persisted<'a> {
	version: u64,
	/// Absent only from a row an earlier Rooms wrote. A row that names the
	/// key holds an id, so `null` is refused like any other misfit.
	#[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
	id: Option<u64>,
	from: Cow<'a, str>,
	text: Cow<'a, str>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	previews: Option<Vec<String>>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	links: Option<Cow<'a, crate::room::links::LineLinks>>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	place: Option<String>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	act: Option<Cow<'a, Act>>,
	at: u64,
}

fn present<'de, D: serde::Deserializer<'de>>(value: D) -> Result<Option<u64>, D::Error> {
	<u64 as serde::Deserialize>::deserialize(value).map(Some)
}

/// A room file's header row, which a file holds only when a withdrawn line
/// left the room's next id above its last row's id plus one, or when the room
/// has threads open. A thread is written as its word and the id of its newest
/// line.
#[derive(serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct HeaderRow {
	version: u64,
	next: u64,
	#[serde(default, skip_serializing_if = "Vec::is_empty")]
	threads: Vec<(String, u64)>,
}

/// What a room file's header row says.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Header {
	/// The id the room's next line takes.
	pub next: u64,
	/// The threads the room has open.
	pub threads: Threads,
}

pub fn encode_header(next: u64, threads: &Threads) -> String {
	#[expect(
		clippy::expect_used,
		reason = "a header is integers and strings, which have no failing serialization arm"
	)]
	serde_json::to_string(&HeaderRow {
		version: LINE_VERSION,
		next,
		threads: threads
			.iter()
			.map(|(word, last)| (word.to_string(), last.get()))
			.collect(),
	})
	.expect("a header encodes")
}

/// Read a room file's first row as its header, when it is one. `Err` is a
/// header no room wrote.
pub fn decode_header(row: &str) -> Result<Option<Header>, Error> {
	let Ok(header) = serde_json::from_str::<HeaderRow>(row) else {
		return Ok(None);
	};
	if header.version != LINE_VERSION {
		return Err(Error::Version);
	}
	// The mark may be one past the last line the room could issue.
	if !(1..=LineId::MAX + 1).contains(&header.next) {
		return Err(Error::Line);
	}
	let open = header.threads.iter().map(|(word, last)| {
		let last = LineId::new(*last).filter(|last| last.get() < header.next)?;
		Some((ThreadWord::new(word).ok()?, last))
	});
	let threads = open
		.collect::<Option<Vec<_>>>()
		.and_then(Threads::restore)
		.ok_or(Error::Line)?;
	Ok(Some(Header {
		next: header.next,
		threads,
	}))
}
pub fn encode_line(line: &KeptLine) -> String {
	let urls = line.previews.urls();
	#[expect(
		clippy::expect_used,
		reason = "a persisted line is strings, an integer, and lists of strings, which have no failing serialization arm"
	)]
	let encoded = serde_json::to_string(&Persisted {
		version: LINE_VERSION,
		id: Some(line.id.get()),
		from: Cow::Borrowed(&line.from),
		text: Cow::Borrowed(&line.text),
		previews: (!urls.is_empty()).then(|| urls.to_vec()),
		links: (!line.links.is_empty()).then_some(Cow::Borrowed(&line.links)),
		place: line.place.encode(),
		act: line.act.as_ref().map(Cow::Borrowed),
		at: line.at,
	})
	.expect("a kept line encodes");
	encoded
}

/// Read one persisted row. A row of another version is refused, and so is
/// one no room could have produced. The row is parsed once and its preview
/// selection built once, so a restore pays one JSON pass and one Markdown
/// walk per line.
pub fn decode_line(row: &str) -> Result<KeptLine, Error> {
	let persisted: Persisted<'_> = serde_json::from_str(row).map_err(|error| {
		if error.is_syntax() || error.is_eof() {
			Error::Json
		} else {
			Error::Line
		}
	})?;
	match persisted.version {
		LINE_VERSION => {}
		1 => return Err(Error::Earlier),
		_ => return Err(Error::Version),
	}
	let id = persisted.id.ok_or(Error::Line)?;
	// A key is written only for something chosen, so an empty one is a row
	// no room wrote.
	let unlinked = persisted.links.as_ref().is_some_and(|links| links.is_empty());
	if persisted.previews.as_ref().is_some_and(Vec::is_empty) || unlinked {
		return Err(Error::Line);
	}
	let (from, text) = (persisted.from.into_owned(), persisted.text.into_owned());
	validate_fields(&from, &text, persisted.at)?;
	let previews = crate::open_graph::Selection::new(&text, persisted.previews.iter().flatten().map(String::as_str))
		.map_err(|_| Error::Line)?;
	let id = LineId::new(id).ok_or(Error::Line)?;
	// A place is written only for a line outside the main stream, and an act
	// only for a line in a thread.
	let place = match persisted.place.as_deref() {
		Some(place) => Place::decode(place).map_err(|_| Error::Line)?,
		None => Place::Main,
	};
	let act = persisted.act.map(Cow::into_owned);
	if place == Place::DirectSession || (act.is_some() && !matches!(place, Place::In(_))) {
		return Err(Error::Line);
	}
	Ok(KeptLine {
		author: None,
		id,
		from,
		text,
		previews,
		links: persisted.links.map(Cow::into_owned).unwrap_or_default(),
		place,
		act,
		at: persisted.at,
	})
}

/// The file a room's history lives in, `<name>.jsonl` with the name encoded
/// the way JavaScript's `encodeURIComponent` encodes it, so a directory of
/// files remains portable across server deployments.
pub fn file_name(room: &str) -> String {
	let mut out = String::with_capacity(room.len() + 6);
	for byte in room.bytes() {
		match byte {
			b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'!' | b'~' | b'*' | b'\'' | b'(' | b')' => {
				out.push(byte as char)
			}
			_ => {
				const DIGITS: &[u8; 16] = b"0123456789ABCDEF";
				out.push('%');
				out.push(DIGITS[(byte >> 4) as usize] as char);
				out.push(DIGITS[(byte & 15) as usize] as char);
			}
		}
	}
	out.push_str(".jsonl");
	out
}

/// The room a file name stands for, when the name is exactly what
/// `file_name` writes for it.
pub fn room_of_file(name: &str) -> Option<String> {
	let encoded = name.strip_suffix(".jsonl")?;
	let bytes = encoded.as_bytes();
	let mut out = Vec::with_capacity(bytes.len());
	let mut at = 0;
	while at < bytes.len() {
		if bytes[at] == b'%' {
			let digit = |byte: u8| (byte as char).to_digit(16).map(|d| d as u8);
			let (high, low) = (digit(*bytes.get(at + 1)?)?, digit(*bytes.get(at + 2)?)?);
			out.push(high << 4 | low);
			at += 3;
		} else {
			out.push(bytes[at]);
			at += 1;
		}
	}
	let room = String::from_utf8(out).ok()?;
	(file_name(&room) == name).then_some(room)
}
