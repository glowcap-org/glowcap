//! Decide what one event means to the bot. Only typed values reach here: the
//! session's mapping has already decided who sent a line, so nothing here
//! compares a nickname. A value past the bounds a session keeps is refused
//! here, so nothing the bot stores can outgrow its files.
use super::rooms::{Attachment, Body, Change, Cursor, Incoming, Kind, Line, Place, Sender, Spot, ThreadWord};
use rooms_application::{
	agents::thread::command_name,
	content::session::workspace::MAX_ID_UNITS,
	room::{
		act::Act,
		inbox::valid_nick,
		line::{MAX_LINE_BYTES, MAX_MESSAGE_FILES},
		line_ref::LineRef,
	},
};
use serde::{Deserialize, Serialize};
use std::borrow::Cow;

/// The longest line id or attachment token the bot keeps.
pub const MAX_NAME_BYTES: usize = 128;
/// The longest attachment file name or media type the bot keeps.
pub const MAX_LABEL_BYTES: usize = 255;

/// The bot's own order of the events it reads. The bot numbers events as it
/// reads them, and a restart numbers the replay from the durable cursor's
/// number, so the same stream gets the same numbers.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Seq(pub u64);

impl Seq {
	pub fn next(self) -> Self {
		Self(self.0.saturating_add(1))
	}
}

/// The information an admitted line carries about who may continue a turn.
#[derive(Clone, Copy)]
pub struct Asker<'a> {
	pub scope: Option<&'a super::rooms::Scope>,
	pub from: Option<&'a str>,
	pub author: Option<rooms_application::room::author::Author>,
}

impl Asker<'_> {
	pub fn matches(self, kind: Kind, other: Asker<'_>) -> bool {
		match kind {
			Kind::Room => self.author.is_some() && self.author == other.author,
			Kind::Direct => self.scope == other.scope && self.from == other.from,
			Kind::Other => false,
		}
	}
}

impl Trigger {
	pub fn asker(&self) -> Asker<'_> {
		Asker {
			scope: self.scope.as_ref(),
			from: self.from.as_deref(),
			author: self.said.as_ref().and_then(LineRef::author),
		}
	}

	/// What the line is shown as saying: its words, or the names of its files
	/// when it carries files alone.
	pub fn shown(&self) -> Cow<'_, str> {
		if !self.text.trim().is_empty() {
			return Cow::Borrowed(&self.text);
		}
		let names: Vec<&str> = self.files.iter().map(|file| file.name.as_str()).collect();
		Cow::Owned(names.join(", "))
	}

	/// What a turn that began with `triggers` is about: the first words said,
	/// or the first line's files when nobody said any.
	pub fn subject(triggers: &[Self]) -> Cow<'_, str> {
		let worded = triggers.iter().find(|trigger| !trigger.text.trim().is_empty());
		worded.or(triggers.first()).map(Self::shown).unwrap_or_default()
	}

	/// The name of the agent's command this line opens with, for a line to
	/// the agent in its session: one in the bot's own thread, or a direct
	/// line. A line in a room's main stream names no command.
	pub fn command(&self) -> Option<&str> {
		if self.from.is_some() && self.thread.is_main() {
			return None;
		}
		command_name(&self.text)
	}
}

/// A line that asks the bot to act. The ledger keeps these, so a restart
/// rebuilds the prompt without asking the session for the line again.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Trigger {
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub scope: Option<super::rooms::Scope>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub opening_until: Option<u64>,
	pub seq: Seq,
	/// The event's own cursor, which names it when it is read again.
	pub event: Cursor,
	/// The line's id in its conversation.
	pub line: String,
	/// The reference a turn names this line by, when the session numbered it.
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub said: Option<LineRef>,
	/// The sender's nickname. A direct line has none.
	pub from: Option<String>,
	pub text: String,
	pub files: Vec<Attachment>,
	/// The thread of the bot's own the line was said in, which its turn
	/// answers in. The main stream for any other line.
	#[serde(default, skip_serializing_if = "Spot::is_main")]
	pub thread: Spot,
}

/// A line in the thread that acts on a live object: who sent it, the line's
/// reference, and the act. Acts are taken as they are read and never kept.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ActLine {
	/// The sender's nickname. A direct line has none.
	pub from: Option<String>,
	/// The private route a direct line came in on.
	pub scope: Option<super::rooms::Scope>,
	pub said: Option<LineRef>,
	pub act: Act,
}

impl ActLine {
	pub fn asker(&self) -> Asker<'_> {
		Asker {
			scope: self.scope.as_ref(),
			from: self.from.as_deref(),
			author: self.said.as_ref().and_then(LineRef::author),
		}
	}
}

/// A line of a conversation that the bot keeps for later turns.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ContextLine {
	/// Only ordinary room context has this provenance. Older, unmarked entries
	/// may include a request refused by the hourly gate.
	#[serde(default)]
	pub ambient: bool,
	pub seq: Seq,
	pub event: Cursor,
	/// The line's id in its conversation, empty on an entry stored without one.
	/// A stored line keeps the id it came with. Where a newer line came with
	/// the same id, [`context`](super::context) clears it as it reads the line
	/// for a prompt or the `fetch` command.
	#[serde(default, skip_serializing_if = "String::is_empty")]
	pub line: String,
	pub from: Option<String>,
	pub text: String,
	/// The files the line carries, as the session described them. The bot keeps
	/// no copy, and a turn's `fetch` command saves one from here.
	#[serde(default, skip_serializing_if = "Vec::is_empty")]
	pub files: Vec<Attachment>,
}

/// A request a turn held, kept as a line.
impl From<&Trigger> for ContextLine {
	fn from(trigger: &Trigger) -> Self {
		Self {
			ambient: false,
			seq: trigger.seq,
			event: trigger.event.clone(),
			line: trigger.line.clone(),
			from: trigger.from.clone(),
			text: trigger.text.clone(),
			files: trigger.files.clone(),
		}
	}
}

#[derive(Debug, PartialEq, Eq)]
pub enum Class {
	/// Nothing to remember and nothing to answer.
	Ignore,
	Context(ContextLine),
	Trigger(Trigger),
	/// A line of the thread that acts on a live object.
	Act(ActLine),
	/// A line no session sends. The reason is for the log.
	Malformed(&'static str),
}

fn bounded(line: &Line) -> Result<(), &'static str> {
	if line.text.len() > MAX_LINE_BYTES {
		return Err("a line is longer than a session allows");
	}
	if line.id.len() > MAX_NAME_BYTES {
		return Err("a line id is longer than the bot keeps");
	}
	if line.files.len() > MAX_MESSAGE_FILES {
		return Err("a line carries more files than a session allows");
	}
	let long_file = line.files.iter().any(|file| {
		file.token.len() > MAX_NAME_BYTES || file.name.len() > MAX_LABEL_BYTES || file.mime.len() > MAX_LABEL_BYTES
	});
	if long_file {
		return Err("an attachment description is longer than the bot keeps");
	}
	Ok(())
}

/// A trigger is a new line in a direct conversation from the other person, a
/// room line in the thread `own` names, or a room line that mentions this
/// member. A line in any other thread is ignored, and any other new line from
/// someone else is context. A line of the thread or of a direct conversation
/// that acts on a live object is an act.
pub fn classify(event: &Incoming, seq: Seq, own: Option<ThreadWord>) -> Class {
	let Body::Line(line) = &event.body else {
		return Class::Ignore;
	};
	let thread = match (event.kind, line.place) {
		(Kind::Room, Place::In(word)) if Some(word) == own => Some(word),
		(Kind::Room, Place::In(_)) => return Class::Ignore,
		_ => None,
	};
	let act = match (&line.act, event.kind, thread) {
		(Some(act), Kind::Direct, _) | (Some(act), Kind::Room, Some(_)) => Some(act),
		(Some(_), _, _) => return Class::Ignore,
		(None, _, _) => None,
	};
	// A line posted with links alone says nothing: there is nothing to
	// remember and nothing to answer. Its first words arrive as a said line.
	let wordless = line.files.is_empty() && line.text.is_empty();
	let says = act.is_none() && (wordless || (line.files.is_empty() && super::gate::is_notice(&line.text)));
	if line.change != Change::Said || says {
		return Class::Ignore;
	}
	let from = match (&line.sender, event.kind) {
		(Sender::Own | Sender::OwnDirect { .. } | Sender::System, _) | (_, Kind::Other) => return Class::Ignore,
		(Sender::Peer | Sender::DirectPeer(_) | Sender::OpeningPeer(_, _), Kind::Direct) => None,
		(Sender::Peer | Sender::DirectPeer(_) | Sender::OpeningPeer(_, _), Kind::Room) => {
			return Class::Malformed("a room line names no sender");
		}
		(Sender::Member(name), _) if !valid_nick(name) => {
			return Class::Malformed("a nickname is not one a session grants");
		}
		(Sender::Member(name), _) => Some(name.clone()),
	};
	if event.conversation.as_str().encode_utf16().nth(MAX_ID_UNITS).is_some() {
		return Class::Malformed("a conversation id is longer than a session allows");
	}
	if let Err(reason) = bounded(line) {
		return Class::Malformed(reason);
	}
	let scope = match &line.sender {
		Sender::DirectPeer(scope) | Sender::OpeningPeer(scope, _) => Some(scope.clone()),
		_ => None,
	};
	if let Some(act) = act {
		return Class::Act(ActLine {
			from,
			scope,
			said: line.said.clone(),
			act: act.clone(),
		});
	}
	let addressed = match event.kind {
		Kind::Direct => true,
		Kind::Room => thread.is_some() || line.mentions.member,
		Kind::Other => false,
	};
	if addressed && !super::reminders::passive(&line.text) {
		Class::Trigger(Trigger {
			opening_until: match line.sender {
				Sender::OpeningPeer(_, until) => Some(until),
				_ => None,
			},
			scope,
			seq,
			event: event.cursor.clone(),
			line: line.id.clone(),
			said: line.said.clone(),
			from,
			text: line.text.clone(),
			files: line.files.clone(),
			thread: Spot(thread.map_or(Place::Main, Place::In)),
		})
	} else {
		Class::Context(ContextLine {
			ambient: true,
			seq,
			event: event.cursor.clone(),
			line: line.id.clone(),
			from,
			text: line.text.clone(),
			files: line.files.clone(),
		})
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::bot::rooms::{ConversationId, Mentions};

	#[test]
	fn room_askers_are_compared_by_seat() {
		use rooms_application::room::author::Author;

		let author = Author::parse("10000000000000000000000000000000").unwrap();
		let other = Author::parse("20000000000000000000000000000000").unwrap();
		let holder = Asker {
			scope: None,
			from: Some("Ada"),
			author: Some(author),
		};
		assert!(holder.matches(
			Kind::Room,
			Asker {
				from: Some("Renamed"),
				..holder
			}
		));
		assert!(!holder.matches(
			Kind::Room,
			Asker {
				author: Some(other),
				..holder
			}
		));
		let unstamped = Asker { author: None, ..holder };
		assert!(!unstamped.matches(Kind::Room, unstamped));
	}

	fn event(kind: Kind, sender: Sender, change: Change, mentions: Mentions) -> Incoming {
		Incoming {
			cursor: Cursor::new("x7").unwrap(),
			conversation: ConversationId::new("c1"),
			kind,
			body: Body::Line(Box::new(Line {
				id: "l7".into(),
				said: None,
				sender,
				change,
				text: "hello".into(),
				files: Vec::new(),
				mentions,
				place: Place::Main,
				act: None,
			})),
		}
	}
	fn member(name: &str) -> Sender {
		Sender::Member(name.into())
	}
	const MENTIONED: Mentions = Mentions {
		member: true,
		room: false,
	};
	const ROOM_WIDE: Mentions = Mentions {
		member: false,
		room: true,
	};

	#[test]
	fn a_direct_line_from_the_other_person_triggers_without_a_mention() {
		let class = classify(
			&event(Kind::Direct, Sender::Peer, Change::Said, Mentions::default()),
			Seq(4),
			None,
		);
		assert!(
			matches!(class, Class::Trigger(t) if t.seq == Seq(4) && t.event.as_str() == "x7" && t.from.is_none() && t.line == "l7")
		);
	}

	#[test]
	fn a_room_line_triggers_only_when_it_mentions_the_member() {
		let plain = classify(
			&event(Kind::Room, member("ann"), Change::Said, Mentions::default()),
			Seq(1),
			None,
		);
		assert!(matches!(plain, Class::Context(line) if line.from.as_deref() == Some("ann")));
		let wide = classify(&event(Kind::Room, member("ann"), Change::Said, ROOM_WIDE), Seq(1), None);
		assert!(
			matches!(wide, Class::Context(_)),
			"a room-wide mention is not a mention of the bot"
		);
		let named = classify(&event(Kind::Room, member("ann"), Change::Said, MENTIONED), Seq(1), None);
		assert!(matches!(named, Class::Trigger(t) if t.from.as_deref() == Some("ann")));
	}

	fn file(index: usize, name: &str) -> Attachment {
		Attachment {
			token: "t".into(),
			index,
			name: name.into(),
			mime: "text/plain".into(),
			size: 1,
			width: 0,
			height: 0,
		}
	}

	#[test]
	fn a_line_of_files_alone_is_shown_by_their_names() {
		let mut incoming = event(Kind::Direct, Sender::Peer, Change::Said, Mentions::default());
		let shown = |incoming: &Incoming| match classify(incoming, Seq(1), None) {
			Class::Trigger(trigger) => trigger.shown().into_owned(),
			other => panic!("not a trigger: {other:?}"),
		};
		let said = shown(&incoming);
		assert!(!said.is_empty());
		let Body::Line(line) = &mut incoming.body else {
			unreachable!()
		};
		line.files = vec![file(0, "plan.pdf"), file(1, "map.png")];
		assert_eq!(shown(&incoming), said, "words are shown as they were said");
		let Body::Line(line) = &mut incoming.body else {
			unreachable!()
		};
		line.text = " \n".into();
		assert_eq!(shown(&incoming), "plan.pdf, map.png");
		let Class::Trigger(files) = classify(&incoming, Seq(1), None) else {
			unreachable!()
		};
		let asked = Trigger {
			text: "what is wrong here?".into(),
			..files.clone()
		};
		assert_eq!(Trigger::subject(&[files.clone(), asked]), "what is wrong here?");
		assert_eq!(Trigger::subject(&[files]), "plan.pdf, map.png");
	}

	#[test]
	fn a_line_that_does_not_address_the_bot_keeps_its_id_and_files() {
		let mut incoming = event(Kind::Room, member("ann"), Change::Said, Mentions::default());
		let Body::Line(line) = &mut incoming.body else {
			unreachable!()
		};
		line.files = vec![file(2, "plan.pdf")];
		let files = line.files.clone();
		assert!(
			matches!(classify(&incoming, Seq(1), None), Class::Context(line) if line.line == "l7" && line.files == files)
		);
	}

	#[test]
	fn a_timer_post_stays_context_even_when_it_addresses_another_bot() {
		for (kind, sender) in [(Kind::Direct, Sender::Peer), (Kind::Room, member("other-bot"))] {
			for prefix in [crate::bot::reminders::PREFIX, crate::bot::reminders::CHECK_IN_PREFIX] {
				let mut incoming = event(kind, sender.clone(), Change::Said, MENTIONED);
				let Body::Line(line) = &mut incoming.body else {
					unreachable!()
				};
				let text = format!("{prefix}@member: pick up the notes");
				line.text = text.clone();
				assert!(matches!(classify(&incoming, Seq(1), None),Class::Context(context) if context.text==text));
			}
		}
	}

	#[test]
	fn own_lines_notices_revisions_and_other_kinds_are_ignored() {
		for (kind, sender, change) in [
			(Kind::Direct, Sender::Own, Change::Said),
			(Kind::Room, Sender::Own, Change::Said),
			(Kind::Room, Sender::System, Change::Said),
			(Kind::Direct, Sender::Peer, Change::Revised),
			(Kind::Room, member("ann"), Change::Revised),
			(Kind::Other, member("ann"), Change::Said),
		] {
			assert_eq!(
				classify(&event(kind, sender, change, MENTIONED), Seq(1), None),
				Class::Ignore
			);
		}
		let other = Incoming {
			body: Body::Other,
			..event(Kind::Room, Sender::Own, Change::Said, MENTIONED)
		};
		assert_eq!(classify(&other, Seq(1), None), Class::Ignore);
	}

	#[test]
	fn a_said_line_with_no_text_and_no_files_is_ignored_and_one_with_either_is_not() {
		for kind in [Kind::Direct, Kind::Room] {
			let mut wordless = event(kind, member("ann"), Change::Said, MENTIONED);
			if let Body::Line(line) = &mut wordless.body {
				line.text = String::new();
			}
			assert_eq!(classify(&wordless, Seq(1), None), Class::Ignore, "{kind:?}");
		}
		let mut filed = event(Kind::Direct, Sender::Peer, Change::Said, Mentions::default());
		if let Body::Line(line) = &mut filed.body {
			line.text = String::new();
			line.files = vec![file(0, "a")];
		}
		assert!(matches!(classify(&filed, Seq(1), None), Class::Trigger(_)));
	}

	#[test]
	fn a_line_past_the_session_bounds_is_refused_whole() {
		let mut long = event(Kind::Direct, Sender::Peer, Change::Said, Mentions::default());
		if let Body::Line(line) = &mut long.body {
			line.text = "x".repeat(MAX_LINE_BYTES + 1);
		}
		assert!(matches!(classify(&long, Seq(1), None), Class::Malformed(_)));
		let mut files = event(Kind::Direct, Sender::Peer, Change::Said, Mentions::default());
		if let Body::Line(line) = &mut files.body {
			line.files = vec![file(0, "a"); MAX_MESSAGE_FILES + 1];
		}
		assert!(matches!(classify(&files, Seq(1), None), Class::Malformed(_)));
		let nameless = event(Kind::Room, Sender::Peer, Change::Said, MENTIONED);
		assert!(matches!(classify(&nameless, Seq(1), None), Class::Malformed(_)));
	}

	fn placed(place: Place) -> Incoming {
		let mut incoming = event(Kind::Room, member("ann"), Change::Said, Mentions::default());
		let Body::Line(line) = &mut incoming.body else {
			unreachable!()
		};
		line.place = place;
		incoming
	}

	#[test]
	fn a_line_in_the_bots_thread_triggers_without_a_mention_and_one_in_another_is_ignored() {
		let own = ThreadWord::from_bits(7);
		let other = ThreadWord::from_bits(8);
		let class = classify(&placed(Place::In(own)), Seq(1), Some(own));
		assert!(matches!(class, Class::Trigger(t) if t.thread == Spot(Place::In(own))));
		assert_eq!(classify(&placed(Place::In(other)), Seq(1), Some(own)), Class::Ignore);
		assert_eq!(classify(&placed(Place::In(own)), Seq(1), None), Class::Ignore);
	}

	#[test]
	fn an_act_is_taken_in_the_bots_thread_or_a_direct_conversation_and_nowhere_else() {
		let own = ThreadWord::from_bits(7);
		let act = Act::new(&format!("{}://a/s/b", "ocapn"), "stop", b"").unwrap();
		let with = |mut incoming: Incoming| {
			let Body::Line(line) = &mut incoming.body else {
				unreachable!()
			};
			line.act = Some(act.clone());
			incoming
		};
		let threaded = with(placed(Place::In(own)));
		assert!(matches!(classify(&threaded, Seq(1), Some(own)), Class::Act(line) if line.act == act));
		let main = with(placed(Place::Main));
		assert_eq!(classify(&main, Seq(1), Some(own)), Class::Ignore);
		let direct = with(event(Kind::Direct, Sender::Peer, Change::Said, Mentions::default()));
		assert!(matches!(classify(&direct, Seq(1), None), Class::Act(_)));
	}
}
