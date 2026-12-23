//! The ledger at every bound stays under the size it reads back.

use super::tests::part;
use super::*;
use crate::bot::{
	classify::{MAX_LABEL_BYTES, MAX_NAME_BYTES, Trigger},
	rooms::{Attachment, Base, Does, Kind, LineLinks, Place, Spot, ThreadWord},
};
use rooms_application::room::line::{MAX_LINE_BYTES, MAX_MESSAGE_FILES};
use rooms_application::room::line_ref::LineRef;
use rooms_application::{
	room::links::{LineLink, MAX_LINE_LINKS},
	room::subject::{LINK_SCHEME, MAX_LINK},
	word::MAX_WORD_BYTES,
};

/// Every text at its bound, made of control characters, which JSON writes at
/// six bytes each.
pub(in crate::bot) fn widest(bytes: usize) -> String {
	"\u{1}".repeat(bytes)
}

pub(in crate::bot) fn widest_trigger(seq: u64) -> Trigger {
	let file = Attachment {
		token: widest(MAX_NAME_BYTES),
		index: usize::MAX,
		name: widest(MAX_LABEL_BYTES),
		mime: widest(MAX_LABEL_BYTES),
		size: usize::MAX,
		width: u32::MAX,
		height: u32::MAX,
	};
	Trigger {
		thread: Spot(Place::In(ThreadWord::from_bits(u128::MAX))),
		opening_until: None,
		scope: None,
		seq: Seq(u64::MAX - seq),
		event: Cursor::new(widest(Cursor::MAX_BYTES)).unwrap(),
		line: widest(MAX_NAME_BYTES),
		said: LineRef::new(
			rooms_application::fields::MAX_SAFE_INTEGER,
			"\u{4e2d}".repeat(rooms_application::room::inbox::MAX_NICK),
			rooms_application::fields::MAX_SAFE_INTEGER,
		)
		.ok(),
		from: Some(widest(rooms_application::room::inbox::MAX_NICK)),
		text: widest(MAX_LINE_BYTES),
		files: vec![file; MAX_MESSAGE_FILES],
	}
}

/// The most links a line carries, each at its bound with every character one
/// JSON writes as two.
fn widest_links() -> LineLinks {
	LineLinks::new((0..MAX_LINE_LINKS).map(|n| {
		let link = format!("{}{n}{}", LINK_SCHEME, "\\".repeat(MAX_LINK - LINK_SCHEME.len() - 1));
		LineLink::new(&"k".repeat(MAX_WORD_BYTES), &link).unwrap()
	}))
	.unwrap()
}

#[test]
fn the_ledger_at_every_bound_stays_under_the_size_it_reads_back() {
	let scratch = rooms_testing::scratch::Scratch::create("bot-ledger-size");
	let store = Store::open(&scratch).unwrap();
	crate::bot::identity::seed(&store).unwrap();
	let key = crate::bot::identity::action_key(store.root()).unwrap();
	let mut ledger = Ledger {
		reply_routes: BTreeMap::new(),
		private: BTreeMap::new(),
		agent: BTreeMap::new(),
		notices: 0,
		moved_out: u64::MAX,
		scheduled: BTreeMap::new(),
		cursor: Cursor::new(widest(Cursor::MAX_BYTES)).unwrap(),
		cursor_seq: Seq(u64::MAX),
		next_turn: TurnId(u64::MAX),
		rows: BTreeMap::new(),
		replaced: (0..MAX_REPLACED)
			.map(|_| Replaced {
				operation: key.mint().unwrap(),
				base: Base(u64::MAX),
				conversation: ConversationId::new(widest(rooms_application::content::session::workspace::MAX_ID_UNITS)),
				text: widest(MAX_LINE_BYTES),
				does: Does::Say {
					links: widest_links(),
					place: Spot(Place::In(ThreadWord::from_bits(u128::MAX))),
				},
			})
			.collect(),
		left: (0..MAX_REPLACED).map(|_| key.mint().unwrap()).collect(),
		replaced_actions: (0..MAX_REPLACED).map(|_| key.mint().unwrap()).collect(),
		unlisted: Some(Unlisted::Paused),
		unsettled: false,
	};
	for id in 0..MAX_OPEN as u64 {
		let scope: crate::bot::rooms::Scope = serde_json::from_value(serde_json::json!({
			"kind":"direct","grant":"f".repeat(64),"target":"e".repeat(64),
			"conversation":widest(rooms_application::content::session::workspace::MAX_ID_UNITS)
		}))
		.unwrap();
		let triggers = (0..MAX_TRIGGERS as u64)
			.map(|seq| Trigger {
				opening_until: Some(u64::MAX),
				scope: Some(scope.clone()),
				..widest_trigger(seq)
			})
			.collect();
		ledger.reply_routes.insert(
			TurnId(u64::MAX - id),
			serde_json::from_value(serde_json::json!({
				"kind":"direct", "grant":"f".repeat(64), "target":"d".repeat(64),
				"conversation":widest(rooms_application::archive::MAX_CONVERSATION_BYTES),
			}))
			.unwrap(),
		);
		ledger.agent.insert(
			TurnId(u64::MAX - id),
			AgentLine::Posting {
				operation: key.mint().unwrap(),
				links: widest_links(),
				place: Spot(Place::Opens(ThreadWord::from_bits(u128::MAX))),
				attempt: Attempt::Sent {
					base: Base(u64::MAX),
					after: Cursor::new(widest(Cursor::MAX_BYTES)).unwrap(),
					looks: u32::MAX,
				},
			},
		);
		ledger.private.insert(
			TurnId(u64::MAX - id),
			crate::bot::direct_context::Speech {
				text: format!("{} [cut]", widest(crate::bot::context::MAX_TEXT_BYTES)),
				scope,
				operation: Some(key.mint().unwrap()),
			},
		);
		ledger.rows.insert(
			TurnId(u64::MAX - id),
			Phase::Running {
				asked: Asked {
					conversation: ConversationId::new(widest(
						rooms_application::content::session::workspace::MAX_ID_UNITS,
					)),
					kind: Kind::Direct,
					triggers,
				},
				runs: Runs {
					spent: u32::MAX,
					progress: Progress::CutOff,
				},
				note: Some(widest(MAX_NOTE_BYTES)),
				called_off: true,
			},
		);
	}
	for id in 0..(MAX_ROWS - MAX_OPEN) as u64 {
		ledger.rows.insert(
			TurnId(id),
			Phase::Done {
				covered: Covered {
					opening_until: Some(u64::MAX),
					events: vec![Cursor::new(widest(Cursor::MAX_BYTES)).unwrap(); MAX_TRIGGERS],
					last: Seq(u64::MAX),
				},
			},
		);
	}
	let running = ledger.encode().unwrap().len();
	assert!(running <= MAX_LEDGER_BYTES, "{running} bytes");
	// A sending row holds its lines in place of its triggers. Check that shape too.
	let parts = (0..crate::bot::reply::MAX_PARTS)
		.map(|_| part(&key.mint().unwrap(), &widest(MAX_LINE_BYTES)))
		.collect::<Vec<_>>();
	for phase in ledger.rows.values_mut().filter(|phase| phase.is_open()) {
		*phase = Phase::Sending {
			conversation: ConversationId::new(widest(rooms_application::content::session::workspace::MAX_ID_UNITS)),
			covered: Covered {
				opening_until: Some(u64::MAX),
				events: vec![Cursor::new(widest(Cursor::MAX_BYTES)).unwrap(); MAX_TRIGGERS],
				last: Seq(u64::MAX),
			},
			content: Content::Answer,
			parts: parts.clone(),
			sent: usize::MAX,
			attempt: Attempt::Sent {
				base: Base(u64::MAX),
				after: Cursor::new(widest(Cursor::MAX_BYTES)).unwrap(),
				looks: u32::MAX,
			},
		};
	}
	let sending = ledger.encode().unwrap().len();
	assert!(sending <= MAX_LEDGER_BYTES, "{sending} bytes");
}
