//! A transcript as it travels: its size at every bound and the references
//! it names.
use super::super::sent::{ENTRY_FRAME_BYTES, HEAD_FRAME_BYTES};
use super::*;
use crate::live::{Numbers, Sent, Snapshot};
use crate::room::line_ref::LineRef;

fn widest_control() -> Option<Control> {
	Some(Control {
		word: word("operate-operate-"),
		reference: Held(u32::MAX),
	})
}

/// An entry with the longest of everything that is not text.
fn widest(body: Body, status: Status) -> Entry {
	Entry {
		id: EntryId(u32::MAX),
		label: word("operate-operate-"),
		voice: Voice::Producer,
		said: None,
		title: "\"".repeat(MAX_TITLE_BYTES),
		status,
		outlined: false,
		began: super::super::MAX_MOMENT,
		ended: status.settled().then_some(super::super::MAX_MOMENT),
		content: Content::Body(body),
	}
}

/// A person's entry that names the widest line a reference can.
fn spoken(body: Body, status: Status) -> Entry {
	let from = "\u{4e2d}".repeat(crate::room::inbox::MAX_NICK);
	Entry {
		voice: Voice::Person,
		said: Some(
			LineRef::new((1 << 53) - 1, from, (1 << 53) - 1)
				.unwrap()
				.with_author(crate::room::author::Author::parse("88888888888888888888888888888888")),
		),
		..widest(body, status)
	}
}

fn list() -> Body {
	let item = Item {
		text: String::new(),
		state: ItemState::Pending,
	};
	Body::List(vec![item; MAX_ITEMS])
}

#[test]
fn the_widest_entry_of_each_form_fits_its_frame() {
	let choices = vec!["\"".into(); MAX_CHOICES];
	let asked = Request {
		prompt: "\u{1}".into(),
		choices: choices.clone(),
		free_text: false,
		answer: None,
		control: widest_control(),
	};
	let answered = Request {
		answer: Some(Answer {
			choice: Some(u8::MAX),
			text: "\u{1}".into(),
		}),
		control: None,
		free_text: true,
		..asked.clone()
	};
	let child = Body::Child(Linked {
		kind: word("operate-operate-"),
		reference: Held(u32::MAX),
	});
	let diff = Body::Diff {
		path: "\"".into(),
		patch: "\u{1}".into(),
	};
	let exchange = Body::Exchange {
		input: "\u{1}".into(),
		output: "\u{1}".into(),
	};
	let entries = [
		widest(Body::Text("\u{1}".into()), Status::Declined),
		spoken(Body::Text("\u{1}".into()), Status::Declined),
		widest(Body::Data("\u{1}".into()), Status::Declined),
		widest(diff, Status::Declined),
		widest(exchange, Status::Declined),
		widest(list(), Status::Declined),
		widest(Body::Request(asked), Status::Active),
		widest(Body::Request(answered), Status::Declined),
		widest(child, Status::Declined),
	];
	for entry in entries {
		let written = serde_json::to_vec(&entry).unwrap().len() + ",".len();
		let text = 2 * entry.title.len() + 6 * entry.content.bytes();
		assert!(written <= ENTRY_FRAME_BYTES + text, "{written} bytes for {entry:?}");
	}
}

#[test]
fn a_transcript_at_every_bound_fits_one_send() {
	let heavy = MAX_BYTES / MAX_BODY_BYTES;
	let entries: Vec<_> = (0..MAX_ENTRIES)
		.map(|at| {
			let id = EntryId(u32::MAX - (MAX_ENTRIES - at) as u32);
			if at < heavy {
				Entry {
					id,
					..spoken(Body::Text("\u{1}".repeat(MAX_BODY_BYTES)), Status::Declined)
				}
			} else {
				Entry {
					id,
					..widest(list(), Status::Declined)
				}
			}
		})
		.collect();
	let state = Tx {
		head: Head {
			title: "\"".repeat(MAX_TITLE_BYTES),
			producer: "\"".repeat(MAX_PRODUCER_BYTES),
			progress: Progress::Working,
			stop: widest_control(),
			room_askers: (1..=super::super::MAX_ROOM_ASKERS)
				.map(|idx| {
					let mut bytes = [0; 16];
					bytes[0] = u8::try_from(idx).unwrap();
					crate::room::author::Author::parse(&crate::fields::lower_hex(&bytes)).unwrap()
				})
				.collect(),
			within: Some(Linked {
				kind: word("operate-operate-"),
				reference: Held(u32::MAX - 1),
			}),
		},
		entries,
		gone: u32::MAX,
		next: u32::MAX,
	};
	state.check().unwrap();
	let empty = Tx {
		entries: Vec::new(),
		..state.clone()
	};
	let frame = |state: Tx| {
		let sent = Sent::Snapshot(Snapshot {
			revision: u64::MAX,
			state,
		});
		sent.encode().unwrap().len()
	};
	assert!(frame(empty) <= HEAD_FRAME_BYTES + 2 * (MAX_TITLE_BYTES + MAX_PRODUCER_BYTES));
	// The bound is not far past what a real transcript can take.
	assert!(frame(state) > Tx::MAX_SENT_BYTES * 3 / 4);
}

#[test]
fn a_send_names_each_reference_once_in_rising_order() {
	let mut state = Tx::new(Head {
		stop: control("steer", 5),
		..head()
	})
	.unwrap();
	let child = Body::Child(Linked {
		kind: word("terminal"),
		reference: Held(2),
	});
	for change in [
		entry(0, "ask", question(9)),
		entry(1, "run", child),
		entry(2, "note", text("done")),
	] {
		state.apply(change).unwrap();
	}
	let whole = Sent::Snapshot(Snapshot {
		revision: 3,
		state: state.clone(),
	});
	assert_eq!(whole.held(), [Held(2), Held(5), Held(9)]);
	// The kind says which numbers are controls and which are other objects,
	// and one number may be both.
	let mut named = Numbers::default();
	Live::held(&state, &mut named);
	assert_eq!(named.controls, [Held(5), Held(9)]);
	assert_eq!(named.linked, [Held(2)]);

	// A share without the word shows a state that names less, so the
	// reference never leaves.
	let shown = state.shown(&follow(Detail::Full, &[], Depth::Whole));
	let shown = Sent::Snapshot(Snapshot {
		revision: 3,
		state: shown,
	});
	assert_eq!(shown.held(), [Held(2)]);

	let step = Sent::<Tx>::Step(crate::live::Step {
		revision: 4,
		changes: vec![
			Change::Stop(control("steer", 8)),
			entry(3, "ask", question(8)),
			Change::Retitle {
				id: EntryId(0),
				title: "again".into(),
			},
		],
	});
	assert_eq!(step.held(), [Held(8)]);
}

#[test]
fn the_widest_change_fits_its_bound() {
	let entry = Entry {
		id: EntryId(u32::MAX - 1),
		..spoken(Body::Text("\u{1}".repeat(MAX_BODY_BYTES)), Status::Declined)
	};
	let widest = Change::Open(Box::new(entry));
	built([widest.clone()]);
	laws::change_bound::<Tx>(&widest);
}
