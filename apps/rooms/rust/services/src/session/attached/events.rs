//! Typed reading of one activity projection row. The runtime owns the row's
//! shape. This decodes it once so a consumer never parses JSON.
use super::Error;
use rooms_application::{
	room::{act::Act, inbox, mentions::Mentions, place::Place},
	server::rooms::MAX_ROOM_OFFLINE,
};
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Kind {
	Room,
	Direct,
	Directory,
	Discovery,
}
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Conversation {
	pub id: String,
	pub kind: Kind,
}
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Change {
	Said,
	Edited,
	Refiled,
	Withdrawn,
}
/// Who numbered a direct line: the member this session speaks for, or the
/// peer the conversation is with.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Author {
	Own,
	Peer,
}
/// A line's identity as both sides of its conversation hold it, so a turn
/// can name the lines that asked it.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Shared {
	/// The line id the room gave a room line.
	Room {
		id: u64,
		author: Option<rooms_application::room::author::Author>,
	},
	/// The number a direct line's author keeps it under. The conversation
	/// names the peer, so an author and a number name one line.
	Direct { author: Author, number: u64 },
}
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Line {
	/// The sender's nickname in a room. A direct conversation has none, its
	/// sender is the peer.
	pub from: Option<String>,
	pub text: String,
	/// The line identity, absent for a line the session does not number.
	pub id: Option<u64>,
	/// The identity both sides share, absent for a line its author did not
	/// number, such as one from a peer that knows no line numbers.
	pub shared: Option<Shared>,
	/// Where a room line belongs. A direct conversation is its own thread, so
	/// its lines are in the main stream.
	pub place: Place,
	/// What the line does to a live object, when it says.
	pub act: Option<Act>,
	/// When the session heard the line, in milliseconds.
	pub at: u64,
	pub change: Change,
	/// The operation the session posted this line under, on a line this
	/// member sent. A sender recognizes its own committed send by it.
	pub operation: Option<String>,
	/// Offline members supplied by the room, including a textless roster update.
	pub offline_names: Option<Vec<String>>,
	/// A room's authenticated membership notice can wake scalar presence reads.
	pub presence_changed: bool,
}
#[derive(Clone, Debug, Eq, PartialEq)]
#[allow(clippy::large_enum_variant, reason = "lines share the event allocation")]
pub enum Notice {
	Line(Line),
	/// Any other notice, by the kind the session named it.
	Other(String),
}
const _: () = assert!(core::mem::size_of::<Notice>() <= 240);

/// One file of an event with what `View::fetch` needs to read it. A caller
/// may keep it, as JSON, to fetch the file later.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct Attachment {
	pub token: String,
	pub index: usize,
	pub name: String,
	pub mime: String,
	pub size: usize,
	pub width: u32,
	pub height: u32,
}
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Event {
	/// Resume reading after this event with this cursor. It is also the token
	/// of the event's attachments.
	pub cursor: String,
	pub at: u64,
	pub conversation: Conversation,
	pub notice: Notice,
	pub mentions: Mentions,
	pub attachments: Vec<Attachment>,
}
/// One read of the session's activity.
#[derive(Debug, Eq, PartialEq)]
pub enum Step {
	/// Nothing newer than `cursor`.
	Idle {
		cursor: String,
	},
	Event(Box<Event>),
	/// Events before `cursor` were discarded unseen. Cached presentation is
	/// stale and the caller must resynchronize from its own source.
	Gap {
		cursor: String,
	},
	/// The event at `cursor` can no longer be shown to this access.
	Unavailable {
		cursor: String,
	},
	/// The row at `cursor` has a cursor the session issues and an event this
	/// reader cannot decode. Reading goes on after it.
	Unreadable {
		cursor: String,
	},
	/// The row at `cursor` is the session's membership report to its pages,
	/// which tells of no conversation. Reading goes on after it.
	Report {
		cursor: String,
	},
}
impl Step {
	pub(super) fn cursor(&self) -> &str {
		match self {
			Self::Event(event) => &event.cursor,
			Self::Idle { cursor }
			| Self::Gap { cursor }
			| Self::Unavailable { cursor }
			| Self::Unreadable { cursor }
			| Self::Report { cursor } => cursor,
		}
	}
}
/// Whether `current`, a cursor from the session now, comes from another run
/// of the session than `earlier`. A cursor names the run it was issued in
/// before its first colon.
pub(super) fn restarted(earlier: &str, current: &str) -> bool {
	earlier.split(':').next() != current.split(':').next()
}
/// What one `View::events` call read, in order.
#[derive(Debug, Default, Eq, PartialEq)]
pub struct Batch {
	pub events: Vec<Event>,
	/// Persist this and pass it to the next call.
	pub cursor: String,
	pub gap: bool,
	pub unavailable: bool,
	/// Events skipped because their rows did not decode.
	pub unreadable: usize,
}

#[derive(Deserialize)]
struct Row {
	cursor: String,
	#[serde(default)]
	gap: bool,
	#[serde(default)]
	unavailable: bool,
	at: Option<u64>,
	data: Option<String>,
	#[serde(default)]
	files: Vec<FileRow>,
}
#[derive(Deserialize)]
struct FileRow {
	name: String,
	mime: String,
	size: usize,
	width: u32,
	height: u32,
}
#[derive(Deserialize)]
struct Envelope {
	target: Target,
	notice: NoticeRow,
	#[serde(default)]
	mentions: Mentions,
}
#[derive(Deserialize)]
struct Target {
	kind: String,
	id: String,
}
#[derive(Deserialize)]
struct NoticeRow {
	kind: String,
	from: Option<String>,
	text: Option<String>,
	marker: Option<Marker>,
	#[serde(default)]
	metadata: Option<serde_json::Value>,
	#[serde(default)]
	place: Option<String>,
	#[serde(default)]
	act: Option<Act>,
	#[serde(default)]
	number: Option<u64>,
	#[serde(default)]
	author: Option<String>,
	#[serde(default, rename = "roomAuthor")]
	room_author: Option<rooms_application::room::author::Author>,
}
#[derive(Deserialize)]
struct Marker {
	id: u64,
	change: String,
}

/// Whether `cursor` has the form the session issues: its run's marker in
/// hexadecimal, a colon, and a decimal position, within the length it reads
/// back. A caller persists the cursor, so any other text is refused here.
fn issued(cursor: &str) -> bool {
	let Some((run, position)) = cursor.split_once(':') else {
		return false;
	};
	cursor.len() <= rooms_runtime::session::managed::MAX_TOKEN_BYTES
		&& !run.is_empty()
		&& run.bytes().all(|byte| byte.is_ascii_hexdigit())
		&& position
			.parse::<u64>()
			.is_ok_and(|parsed| parsed.to_string() == position)
}

/// Decode one row. A row whose cursor the session could have issued and
/// whose event does not decode is `Unreadable` at that cursor, so a reader
/// passes it. A row without such a cursor is malformed, because nothing says
/// where to read next.
pub(super) fn decode(raw: &str) -> Result<Step, Error> {
	let value: serde_json::Value = serde_json::from_str(raw).map_err(|_| Error::Malformed("activity row"))?;
	let Some(cursor) = value.get("cursor").and_then(serde_json::Value::as_str) else {
		return Err(Error::Malformed("activity cursor"));
	};
	if !issued(cursor) {
		return Err(Error::Malformed("activity cursor"));
	}
	let cursor = cursor.to_owned();
	match event(value) {
		Err(Error::Malformed(_)) => Ok(Step::Unreadable { cursor }),
		step => step,
	}
}

fn offline_names(metadata: &serde_json::Value) -> Option<Vec<String>> {
	let presence = metadata.get("presence")?;
	if presence.get("kind")?.as_str()? != "offline" {
		return None;
	}
	let names = presence.get("names")?.as_array()?;
	if names.len() > MAX_ROOM_OFFLINE {
		return None;
	}
	names
		.iter()
		.map(|value| value.as_str().filter(|name| inbox::valid_nick(name)).map(str::to_owned))
		.collect()
}

fn event(value: serde_json::Value) -> Result<Step, Error> {
	let row: Row = serde_json::from_value(value).map_err(|_| Error::Malformed("activity row"))?;
	if row.unavailable {
		return Ok(Step::Unavailable { cursor: row.cursor });
	}
	if row.gap {
		return Ok(Step::Gap { cursor: row.cursor });
	}
	let (data, at) = match (row.data, row.at) {
		(None, None) => return Ok(Step::Idle { cursor: row.cursor }),
		(Some(data), Some(at)) => (data, at),
		_ => return Err(Error::Malformed("activity row")),
	};
	let envelope: Envelope = serde_json::from_str(&data).map_err(|_| Error::Malformed("activity envelope"))?;
	if envelope.target.kind == "session" && envelope.notice.kind == "membership" {
		return Ok(Step::Report { cursor: row.cursor });
	}
	let kind = match envelope.target.kind.as_str() {
		"room" => Kind::Room,
		"direct" => Kind::Direct,
		"directory" => Kind::Directory,
		"discovery" => Kind::Discovery,
		_ => return Err(Error::Malformed("conversation kind")),
	};
	let notice = match (envelope.notice.kind.as_str(), envelope.notice.text) {
		("line", Some(text)) => {
			let change = match envelope.notice.marker.as_ref().map(|marker| marker.change.as_str()) {
				None | Some("said") => Change::Said,
				Some("edited") => Change::Edited,
				Some("refiled") => Change::Refiled,
				Some("withdrawn") => Change::Withdrawn,
				Some(_) => return Err(Error::Malformed("line change")),
			};
			let id = envelope.notice.marker.as_ref().map(|marker| marker.id);
			let shared = match (kind, id, envelope.notice.number, envelope.notice.author.as_deref()) {
				(Kind::Room, Some(id), _, _) => Some(Shared::Room {
					id,
					author: envelope.notice.room_author,
				}),
				(Kind::Direct, _, Some(number), Some("own")) => Some(Shared::Direct {
					author: Author::Own,
					number,
				}),
				(Kind::Direct, _, Some(number), Some("peer")) => Some(Shared::Direct {
					author: Author::Peer,
					number,
				}),
				_ => None,
			};
			let place = match envelope.notice.place.as_deref() {
				None => Place::Main,
				Some(place) => Place::decode(place).map_err(|_| Error::Malformed("line place"))?,
			};
			let room_notice = kind == Kind::Room && envelope.notice.from.as_deref() == Some(inbox::ROOM);
			let offline_names = if room_notice {
				envelope.notice.metadata.as_ref().and_then(offline_names)
			} else {
				None
			};
			Notice::Line(Line {
				from: envelope.notice.from,
				text,
				id,
				shared,
				place,
				act: envelope.notice.act,
				at,
				change,
				operation: envelope
					.notice
					.metadata
					.as_ref()
					.and_then(|metadata| metadata.get("operation")?.as_str())
					.map(str::to_owned),
				offline_names,
				presence_changed: room_notice
					&& envelope.notice.metadata.as_ref().is_some_and(|metadata| {
						matches!(
							metadata
								.get("presence")
								.and_then(|value| value.get("kind"))
								.and_then(|kind| kind.as_str()),
							Some("roster" | "join" | "leave" | "offline")
						)
					}),
			})
		}
		(other, _) => Notice::Other(other.into()),
	};
	let attachments = row
		.files
		.into_iter()
		.enumerate()
		.map(|(index, file)| Attachment {
			token: row.cursor.clone(),
			index,
			name: file.name,
			mime: file.mime,
			size: file.size,
			width: file.width,
			height: file.height,
		})
		.collect();
	Ok(Step::Event(Box::new(Event {
		cursor: row.cursor,
		at,
		conversation: Conversation {
			id: envelope.target.id,
			kind,
		},
		notice,
		mentions: envelope.mentions,
		attachments,
	})))
}

impl<D: super::Deadline + super::Tasks + Clone + 'static> super::View<D> {
	/// Re-read one occurrence under its original admission. A reused
	/// conversation id, an expired event or a restarted journal cannot match.
	pub async fn still_presents(&self, cursor: &str, conversation: &Conversation) -> Result<bool, Error> {
		let Some((run, position)) = cursor.split_once(':') else {
			return Ok(false);
		};
		let Some(previous) = position.parse::<u64>().ok().and_then(|n| n.checked_sub(1)) else {
			return Ok(false);
		};
		let before = format!("{run}:{previous}");
		let raw = match self.reader.read(&before, false).await {
			Ok(raw) => raw,
			Err(error) => {
				return match self.read_failure(error, &before).await {
					Error::Stale => Ok(false),
					other => Err(other),
				};
			}
		};
		Ok(
			matches!(decode(&raw)?,Step::Event(current) if current.cursor == cursor && &current.conversation == conversation),
		)
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn an_attached_reader_receives_the_members_in_a_textless_offline_roster() {
		let notice = |sender: &str, names: &[&str]| {
			let data = serde_json::json!({
				"target": {"kind":"room","id":"r"},
				"notice": {"kind":"line","from":sender,"text":"",
					"metadata":{"presence":{"kind":"offline","names":names}}}
			});
			let Step::Event(event) = decode(&row(&data.to_string())).unwrap() else {
				panic!("expected an activity event");
			};
			let Notice::Line(line) = event.notice else {
				panic!("expected a room line");
			};
			line.offline_names
		};
		assert_eq!(notice(inbox::ROOM, &["Ada, Bo"]), Some(vec!["Ada, Bo".into()]));
		assert_eq!(
			notice(inbox::ROOM, &["Ada", "Bo"]),
			Some(vec!["Ada".into(), "Bo".into()])
		);
		assert_eq!(notice("Ada", &["Bo"]), None);
		assert_eq!(notice(inbox::ROOM, &["Ada", "here"]), None);
	}

	fn row(data: &str) -> String {
		serde_json::json!({"cursor":"ab:2","head":"ab:9","at":7,"data":data,
			"files":[{"name":"a.txt","mime":"text/plain","size":3,"width":0,"height":0}]})
		.to_string()
	}
	#[test]
	fn a_room_line_decodes_with_its_mentions_and_files() {
		let data = r#"{"target":{"kind":"room","id":"r"},"notice":{"kind":"line","from":"bo","text":"hi @zoe",
			"marker":{"id":4,"change":"edited"}},"mentions":{"member":true,"room":false}}"#;
		let Step::Event(event) = decode(&row(data)).unwrap() else {
			panic!("an event")
		};
		assert_eq!(event.cursor, "ab:2");
		assert_eq!(event.conversation.kind, Kind::Room);
		assert!(event.mentions.member && !event.mentions.room);
		let Notice::Line(line) = event.notice else {
			panic!("a line")
		};
		assert_eq!(
			(line.from.as_deref(), line.id, line.change),
			(Some("bo"), Some(4), Change::Edited)
		);
		assert_eq!(event.attachments[0].token, "ab:2");
		assert_eq!(event.attachments[0].index, 0);
		assert_eq!(line.operation, None);
	}
	#[test]
	fn an_own_line_carries_the_operation_it_was_posted_under() {
		let own = r#"{"target":{"kind":"direct","id":"d"},"notice":{"kind":"line","from":"me","text":"yo",
			"metadata":{"operation":"op-1"},"marker":{"id":2,"change":"said"}},"mentions":{"member":false,"room":false}}"#;
		let Step::Event(event) = decode(&row(own)).unwrap() else {
			panic!("an event")
		};
		let Notice::Line(line) = event.notice else {
			panic!("a line")
		};
		assert_eq!(line.operation.as_deref(), Some("op-1"));
		let presence = r#"{"target":{"kind":"room","id":"r"},"notice":{"kind":"line","from":"bo","text":"x",
			"metadata":{"presence":"here"},"marker":{"id":3,"change":"said"}},"mentions":{"member":false,"room":false}}"#;
		let Step::Event(event) = decode(&row(presence)).unwrap() else {
			panic!("an event")
		};
		assert!(matches!(event.notice, Notice::Line(Line { operation: None, .. })));
	}
	#[test]
	fn a_direct_line_has_no_sender_and_other_notices_keep_their_kind() {
		let direct = r#"{"target":{"kind":"direct","id":"d"},"notice":{"kind":"line","text":"yo",
			"marker":{"id":1,"change":"said"}},"mentions":{"member":false,"room":false}}"#;
		let Step::Event(event) = decode(&row(direct)).unwrap() else {
			panic!("an event")
		};
		assert_eq!(event.conversation.kind, Kind::Direct);
		assert!(matches!(event.notice, Notice::Line(Line { from: None, .. })));
		let typing = r#"{"target":{"kind":"room","id":"r"},"notice":{"kind":"typing","name":"bo","on":true},"mentions":{"member":false,"room":false}}"#;
		let Step::Event(event) = decode(&row(typing)).unwrap() else {
			panic!("an event")
		};
		assert_eq!(event.notice, Notice::Other("typing".into()));
	}
	fn line_of(data: &str) -> Line {
		let Step::Event(event) = decode(&row(data)).unwrap() else {
			panic!("an event")
		};
		let Notice::Line(line) = event.notice else {
			panic!("a line")
		};
		line
	}
	#[test]
	fn a_room_line_carries_its_shared_id_place_act_and_time() {
		let on = concat!("oca", "pn://abc");
		let data = format!(
			r#"{{"target":{{"kind":"room","id":"r"}},"notice":{{"kind":"line","from":"bo","text":"go",
			"marker":{{"id":4,"change":"said"}},"roomAuthor":"88888888888888888888888888888888","place":"in:0123456789abcdef0123456789abcdef","act":["{on}","stop",""]}},
			"mentions":{{"member":false,"room":false}}}}"#
		);
		let line = line_of(&data);
		assert_eq!(
			line.shared,
			Some(Shared::Room {
				id: 4,
				author: rooms_application::room::author::Author::parse("88888888888888888888888888888888")
			})
		);
		assert_eq!(
			line.place,
			Place::decode("in:0123456789abcdef0123456789abcdef").unwrap()
		);
		assert_eq!(line.act, Some(Act::new(on, "stop", b"").unwrap()));
		assert_eq!(line.at, 7);
		let plain = line_of(
			r#"{"target":{"kind":"room","id":"r"},"notice":{"kind":"line","from":"bo","text":"x",
			"marker":{"id":5,"change":"said"}},"mentions":{"member":false,"room":false}}"#,
		);
		assert_eq!(
			(plain.place, plain.act, plain.shared),
			(Place::Main, None, Some(Shared::Room { id: 5, author: None }))
		);
	}
	#[test]
	fn a_direct_line_is_shared_by_its_author_and_number() {
		let on = concat!("oca", "pn://abc");
		let said = |author: &str, number: &str| {
			line_of(&format!(
				r#"{{"target":{{"kind":"direct","id":"d"}},"notice":{{"kind":"line","text":"go",
				"marker":{{"id":1,"change":"said"}},{author}{number}"act":["{on}","stop",""]}},
				"mentions":{{"member":false,"room":false}}}}"#
			))
		};
		let peer = said(r#""author":"peer","#, r#""number":9,"#);
		assert_eq!(
			peer.shared,
			Some(Shared::Direct {
				author: Author::Peer,
				number: 9
			})
		);
		assert_eq!(peer.act, Some(Act::new(on, "stop", b"").unwrap()));
		assert_eq!((peer.place, peer.at), (Place::Main, 7));
		let own = said(r#""author":"own","#, r#""number":3,"#);
		assert_eq!(
			own.shared,
			Some(Shared::Direct {
				author: Author::Own,
				number: 3
			})
		);
		// A peer that sends no number leaves the line without a shared id.
		assert_eq!(said(r#""author":"peer","#, "").shared, None);
	}
	#[test]
	fn a_line_with_a_place_that_does_not_read_is_malformed() {
		let data = r#"{"target":{"kind":"room","id":"r"},"notice":{"kind":"line","text":"x",
			"marker":{"id":1,"change":"said"},"place":"nowhere"},"mentions":{"member":false,"room":false}}"#;
		assert!(matches!(decode(&row(data)), Ok(Step::Unreadable { .. })));
	}
	#[test]
	fn the_sessions_membership_report_is_passed_and_never_unreadable() {
		let data = r#"{"target":{"kind":"session","id":""},"notice":{"kind":"membership",
			"report":{"ready":1,"failures":[]}},"mentions":{"member":false,"room":false}}"#;
		assert_eq!(decode(&row(data)).unwrap(), Step::Report { cursor: "ab:2".into() });
	}
	#[test]
	fn idle_gap_and_unavailable_are_distinct_and_carry_their_cursor() {
		assert_eq!(
			decode(r#"{"cursor":"ab:0","head":"ab:0"}"#).unwrap(),
			Step::Idle { cursor: "ab:0".into() }
		);
		assert_eq!(
			decode(r#"{"cursor":"ab:1","head":"ab:9","gap":true}"#).unwrap(),
			Step::Gap { cursor: "ab:1".into() }
		);
		assert_eq!(
			decode(r#"{"cursor":"ab:1","head":"ab:9","unavailable":true}"#).unwrap(),
			Step::Unavailable { cursor: "ab:1".into() }
		);
	}
	#[test]
	fn a_row_without_a_cursor_is_malformed_and_one_with_a_cursor_is_skipped_by_it() {
		assert!(matches!(decode("not json"), Err(Error::Malformed(_))));
		assert!(matches!(decode(r#"{"at":7}"#), Err(Error::Malformed(_))));
		let kind = r#"{"target":{"kind":"moon","id":"r"},"notice":{"kind":"ended"}}"#;
		assert_eq!(decode(&row(kind)).unwrap(), Step::Unreadable { cursor: "ab:2".into() });
		let half = [r#"{"cursor":"ab:2","at":7}"#, r#"{"cursor":"ab:2","data":"{}"}"#];
		for raw in half {
			assert_eq!(
				decode(raw).unwrap(),
				Step::Unreadable { cursor: "ab:2".into() },
				"{raw}"
			);
		}
	}
	#[test]
	fn a_cursor_the_session_could_not_have_issued_is_refused() {
		let long = format!("{}:1", "a".repeat(rooms_runtime::session::managed::MAX_TOKEN_BYTES));
		for cursor in [
			"",
			"ab",
			":1",
			"xy:1",
			"ab:",
			"ab:-1",
			"ab:01",
			"ab:1:2",
			"ab:1 ",
			long.as_str(),
		] {
			let raw = serde_json::json!({ "cursor": cursor }).to_string();
			assert!(matches!(decode(&raw), Err(Error::Malformed(_))), "{cursor:?}");
		}
		let longest = format!("{}:1", "a".repeat(rooms_runtime::session::managed::MAX_TOKEN_BYTES - 2));
		assert!(decode(&serde_json::json!({ "cursor": longest }).to_string()).is_ok());
	}
}
