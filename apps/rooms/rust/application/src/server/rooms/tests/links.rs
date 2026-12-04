//! A room keeps a line's links, repeats them to every reader, and gives them
//! up when the line is withdrawn.
use super::*;
use crate::room::{inbox, links::LineLinks, test_value::ValueEncoder};
use alloc::string::String;

fn linked() -> LineLinks {
	LineLinks::fixture()
}

/// The text and the links a reader takes from a line notice as the room
/// encodes it.
fn read(notice: &Notice) -> (String, LineLinks) {
	let args = wire::arguments(notice, &mut ValueEncoder).unwrap();
	let Ok(inbox::Notice::Line(message)) = inbox::read(inbox::NOTIFY, &args) else {
		panic!("a line notice reads as a line");
	};
	(message.text.into(), message.links)
}

/// The change word and id a reader takes from a line notice as the room
/// encodes it.
fn marked(notice: &Notice) -> Option<(ChangeKind, crate::room::message::LineId)> {
	let args = wire::arguments(notice, &mut ValueEncoder).unwrap();
	let Ok(inbox::Notice::Line(message)) = inbox::read(inbox::NOTIFY, &args) else {
		panic!("a line notice reads as a line");
	};
	message.marker.map(|marker| (marker.kind, marker.id))
}

#[test]
fn a_room_keeps_a_lines_links_and_repeats_them_until_it_is_withdrawn() {
	let mut world = World::new(true);
	let entrance = world.open(1, "Garden", RoomPolicy::Open);
	let alice = world.join(1, &entrance, "Alice").membership;
	world.join(2, &entrance, "Bob");
	let carried = Carried {
		links: linked(),
		..Carried::default()
	};
	let (line, said) = world
		.rooms
		.post_delivered(&entrance.room, alice, "", carried, 5, None)
		.unwrap();
	assert_eq!(said.effects.tells.len(), 2, "every member hears the line");
	for tell in &said.effects.tells {
		assert_eq!(read(&tell.notice), (String::new(), linked()));
	}
	let kept = |world: &World| -> Vec<_> {
		let rows = world.rooms.history(&entrance.room, alice, None).unwrap();
		rows.map(|row| (row.text.clone(), row.links.clone())).collect()
	};
	assert_eq!(kept(&world), [(String::new(), linked())]);
	// The first words of a line posted without any are announced as said under
	// the line's own id, and the line stays about what it links.
	let args = [Value::Text("the answer".into())];
	let first = world.rooms.line_verb(1, line, "edit", &args, 0).unwrap();
	let id = world.rooms.line_id(line).unwrap();
	for tell in &first.effects.tells {
		assert!(
			matches!(&tell.notice, Notice::Line { marker: Some((ChangeKind::Said, said)), .. } if *said == id),
			"every member hears the first words as said"
		);
		assert_eq!(read(&tell.notice), ("the answer".into(), linked()));
		assert_eq!(
			marked(&tell.notice),
			Some((ChangeKind::Said, id)),
			"a reader is told it is said"
		);
	}
	assert_eq!(kept(&world), [("the answer".into(), linked())]);
	// A second rewrite is an edit.
	let args = [Value::Text("the better answer".into())];
	let edited = world.rooms.line_verb(1, line, "edit", &args, 0).unwrap();
	assert!(matches!(
		&edited.effects.tells[0].notice,
		Notice::Line {
			marker: Some((ChangeKind::Edited, _)),
			..
		}
	));
	assert_eq!(kept(&world), [("the better answer".into(), linked())]);
	// With no caption and no files it is still a line, because it links.
	let args = [Value::Text(String::new())];
	let refiled = world.rooms.line_verb(1, line, "refile", &args, 0).unwrap();
	assert!(matches!(
		&refiled.effects.tells[0].notice,
		Notice::Line {
			marker: Some((ChangeKind::Refiled, _)),
			..
		}
	));
	assert_eq!(read(&refiled.effects.tells[0].notice), (String::new(), linked()));
	assert!(world.rooms.line_answers(line));
	// Withdrawing it gives up the links with the text.
	let withdrawn = world.rooms.line_verb(1, line, "withdraw", &[] as &[Value], 0).unwrap();
	assert_eq!(
		read(&withdrawn.effects.tells[0].notice),
		(String::new(), LineLinks::default())
	);
	assert!(kept(&world).is_empty() && !world.rooms.line_answers(line));
	// A line that links nothing is withdrawn by the same refile.
	let (plain, _) = world.rooms.post(&entrance.room, alice, "hello", 6).unwrap();
	let refiled = world.rooms.line_verb(1, plain, "refile", &args, 0).unwrap();
	assert!(matches!(
		&refiled.effects.tells[0].notice,
		Notice::Line {
			marker: Some((ChangeKind::Withdrawn, _)),
			..
		}
	));
}
