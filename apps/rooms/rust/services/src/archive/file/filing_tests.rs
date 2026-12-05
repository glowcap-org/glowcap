//! A line's filing is part of its record on disk: a restarted archive reads
//! back the place, act, and number it kept.
use super::*;
use rooms_application::{
	archive::{Body, ConversationKind, Coordinates, Filing, LineState},
	room::{act::Act, message::LineId, place::Place},
};
use rooms_testing::scratch::Scratch;

fn line(id: &str, kind: ConversationKind, filing: Filing) -> Record {
	Record::new(
		Coordinates {
			source: "source".into(),
			generation: "generation".into(),
			id: id.into(),
		},
		"directory".into(),
		Body::Line {
			conversation_kind: kind,
			conversation: "garden".into(),
			from: "alice".into(),
			text: "go".into(),
			mine: false,
			at: 1,
			order: 1,
			state: LineState::Present,
			previews: Default::default(),
			links: Default::default(),
			attachments: vec![],
			filing: filing.kept(),
		},
	)
	.unwrap()
}

#[tokio::test]
async fn a_restarted_archive_keeps_where_a_line_was_filed_and_its_number() {
	let temp = Scratch::create("archive-rust");
	let on = concat!("oca", "pn://abc.tcp-testing-only/s/one");
	let thread = Filing {
		place: Place::decode("in:0123456789abcdef0123456789abcdef").unwrap(),
		act: Some(Box::new(Act::new(on, "stop", b"").unwrap())),
		number: None,
	};
	let numbered = Filing {
		number: LineId::new(41),
		..Filing::default()
	};
	let records = [
		line("thread", ConversationKind::Room, thread),
		line("direct", ConversationKind::Direct, numbered),
		line("plain", ConversationKind::Room, Filing::default()),
	];
	let mut archive = FileArchive::open(&temp, Options::default()).await.unwrap();
	for record in &records {
		archive.put(record.clone()).await.unwrap();
	}
	drop(archive);
	let mut restarted = FileArchive::open(&temp, Options::default()).await.unwrap();
	let page = restarted.read(&Filter::default(), 0, 128).await.unwrap();
	let kept: Vec<_> = page.records.iter().map(|row| row.record.as_ref().clone()).collect();
	assert_eq!(kept, records);
	let Body::Line { filing, .. } = kept[1].body() else {
		panic!("a line");
	};
	assert_eq!(Filing::of(filing).number, LineId::new(41));
}
