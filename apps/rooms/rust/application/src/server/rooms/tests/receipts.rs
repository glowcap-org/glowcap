//! Receipt delivery changes one subscriber's representation, never authority.
use super::*;
use crate::room::receipt;
use crate::room::test_value::ValueEncoder;

impl wire::Encoder for ValueEncoder {
	type Error = core::convert::Infallible;
	fn blob(&mut self, _: &crate::files::Blob) -> Result<Value, Self::Error> {
		panic!("text receipt has no file")
	}
}

#[test]
fn rejected_delivery_releases_only_the_calling_subscribers_request() {
	let mut world = World::new(true);
	let entrance = world.open(1, "Garden", RoomPolicy::Open);
	let alice = world.join(1, &entrance, "Alice").membership;
	world.join(2, &entrance, "Bob");
	let effects = world
		.rooms
		.reject_delivery(&entrance.room, alice, Delivery { caller: 1, request: 7 });
	assert_eq!(effects.tells.len(), 1);
	let heard = notices(&effects, 1);
	assert_eq!(wire::verb(heard[0]), receipt::REJECTED);
	assert_eq!(
		wire::arguments(heard[0], &mut ValueEncoder).unwrap(),
		vec![Value::Integer(7)]
	);
	assert!(
		world
			.rooms
			.reject_delivery(&entrance.room, alice, Delivery { caller: 2, request: 7 })
			.tells
			.is_empty()
	);
}

#[test]
fn receipts_omit_text_only_for_the_subscriber_that_retained_it() {
	let mut world = World::new(true);
	let entrance = world.open(1, "Garden", RoomPolicy::Open);
	let alice = world.join(1, &entrance, "Alice").membership;
	world.join(2, &entrance, "Bob");
	for size in [0, 1, 16, 256, 8192] {
		for request in [0, receipt::MAX_REQUEST] {
			let text = "x".repeat(size);
			let (_, mutation) = world
				.rooms
				.post_delivered(
					&entrance.room,
					alice,
					&text,
					Default::default(),
					1,
					Some(Delivery { caller: 1, request }),
				)
				.unwrap();
			let heard = notices(&mutation.effects, 1);
			assert_eq!(heard.len(), 1);
			assert_eq!(wire::verb(heard[0]), receipt::TAG);
			let Notice::Receipt { id, .. } = heard[0] else {
				panic!("sender receipt")
			};
			assert_eq!(
				wire::arguments(heard[0], &mut ValueEncoder).unwrap(),
				vec![
					Value::Integer(request),
					Value::Integer(id.get()),
					Value::Text("Alice".into()),
					Value::Boolean(false),
					Value::Boolean(false)
				]
			);
			assert!(matches!(notices(&mutation.effects, 2)[0], Notice::Line { line, .. } if line.text == text));
		}
	}
	for delivery in [None, Some(Delivery { caller: 2, request: 7 })] {
		let (_, mutation) = world
			.rooms
			.post_delivered(&entrance.room, alice, "delegated", Default::default(), 2, delivery)
			.unwrap();
		for connection in [1, 2] {
			assert!(
				matches!(notices(&mutation.effects, connection)[0], Notice::Line { line, .. } if line.from == "Alice" && line.text == "delegated")
			);
		}
	}
}

#[test]
fn a_receipted_line_keeps_delegated_edit_and_withdraw_broadcasts() {
	let mut world = World::new(true);
	let entrance = world.open(1, "Garden", RoomPolicy::Open);
	let alice = world.join(1, &entrance, "Alice").membership;
	world.join(2, &entrance, "Bob");
	let (line, _) = world
		.rooms
		.post_delivered(
			&entrance.room,
			alice,
			"original",
			Default::default(),
			1,
			Some(Delivery { caller: 1, request: 0 }),
		)
		.unwrap();
	for (verb, args, expected) in [
		("edit", vec![Value::Text("changed".into())], ChangeKind::Edited),
		("withdraw", vec![], ChangeKind::Withdrawn),
	] {
		let mutation = world.rooms.line_verb(2, line, verb, &args, 0).unwrap();
		for connection in [1, 2] {
			assert!(
				matches!(notices(&mutation.effects, connection)[0], Notice::Line { marker: Some((kind, _)), .. } if *kind == expected)
			);
		}
	}
}

#[test]
fn file_receipts_carry_the_rooms_normalized_caption() {
	let mut world = World::new(false);
	let entrance = world.open(1, "Garden", RoomPolicy::Open);
	let alice = world.join(1, &entrance, "Alice").membership;
	world.join(2, &entrance, "Bob");
	world.join(3, &entrance, "Chris");
	for (caption, normalized, expected) in [("", true, "picture.png"), ("caption", false, "caption")] {
		let description = crate::files::FileDescription::parse("picture.png", "image/png", 3, 2, 2).unwrap();
		world.rooms.attach(&entrance.room, alice, description, 0).unwrap();
		let (_, mutation) = world
			.rooms
			.post_files(
				&entrance.room,
				alice,
				caption,
				Default::default(),
				1,
				0,
				Some(Delivery { caller: 1, request: 1 }),
			)
			.unwrap();
		// Each reader needs a capability minted on its own connection.
		assert_eq!(wire::batches(&mutation.effects.tells).count(), 3);
		assert!(
			matches!(notices(&mutation.effects, 1)[0], Notice::Receipt { normalized: changed, line, files, .. } if *changed == normalized && line.text == expected && files.len() == 1)
		);
		assert!(
			matches!(notices(&mutation.effects, 2)[0], Notice::Line { line, files, .. } if line.text == expected && files.len() == 1)
		);
	}
}

#[test]
fn correlation_belongs_to_the_exact_calling_subscription_and_preserves_the_full_line() {
	let mut world = World::new(true);
	let entrance = world.open(1, "Garden", RoomPolicy::Open);
	let alice = world.join(1, &entrance, "Alice").membership;
	world.join(2, &entrance, "Bob");
	for operation in ["first", "second"] {
		let (line, mut mutation) = world
			.rooms
			.post_delivered(&entrance.room, alice, "identical text", Default::default(), 1, None)
			.unwrap();
		world
			.rooms
			.correlate(&entrance.room, alice, 1, operation, line, &mut mutation);
		assert_eq!(wire::batches(&mutation.effects.tells).count(), 2);
		let own = notices(&mutation.effects, 1);
		assert!(matches!(own[0], Notice::CorrelatedLine { operation: id, .. } if id == operation));
		assert!(matches!(notices(&mutation.effects, 2)[0], Notice::Line { .. }));
		let wire = wire::arguments(own[0], &mut ValueEncoder).unwrap();
		assert_eq!(
			&wire[..2],
			&[Value::Text("Alice".into()), Value::Text("identical text".into())]
		);
		use crate::room::inbox::{self, Notice as InboxNotice, metadata::Metadata};
		let (InboxNotice::Line(parsed), author) = inbox::read_with_author(wire::verb(own[0]), &wire).unwrap() else {
			panic!("the correlated line must reach the inbox");
		};
		assert_eq!(parsed.text, "identical text");
		assert!(matches!(parsed.metadata, Some(Metadata::Operation(id)) if id == operation));
		assert_eq!(
			author,
			Some(world.rooms.membership_author(&entrance.room, alice).unwrap())
		);
	}
	let (line, mut delegated) = world
		.rooms
		.post_delivered(&entrance.room, alice, "delegated", Default::default(), 1, None)
		.unwrap();
	world
		.rooms
		.correlate(&entrance.room, alice, 2, "foreign", line, &mut delegated);
	assert!(matches!(notices(&delegated.effects, 1)[0], Notice::Line { .. }));
}

#[test]
fn batching_preserves_every_inbox_and_its_exact_arguments() {
	let mut world = World::new(true);
	let entrance = world.open(1, "Garden", RoomPolicy::Open);
	let seats = ["Alice", "Bob", "Chris", "Dana", "Eve"];
	let mut members = Vec::new();
	for (index, nick) in seats.iter().enumerate() {
		members.push(world.join(index as u32 + 1, &entrance, nick).membership);
	}
	for (index, member) in members.into_iter().enumerate() {
		let caller = index as u32 + 1;
		let mut tells = Vec::new();
		for receipt in [None, None, Some(Delivery { caller, request: 7 })] {
			let (_, mutation) = world
				.rooms
				.post_delivered(&entrance.room, member, "same text", Default::default(), 1, receipt)
				.unwrap();
			tells.extend(mutation.effects.tells);
		}
		let mut delivered = 0;
		for batch in wire::batches(&tells) {
			let first = &batch[0].notice;
			let args = wire::arguments(first, &mut ValueEncoder).unwrap();
			for tell in batch {
				assert!(core::ptr::eq(tell, &tells[delivered]));
				assert_eq!(wire::verb(first), wire::verb(&tell.notice));
				assert_eq!(args, wire::arguments(&tell.notice, &mut ValueEncoder).unwrap());
				delivered += 1;
			}
		}
		assert_eq!(delivered, tells.len());
		assert_eq!(wire::batches(&tells[..seats.len()]).count(), 1);
	}
}
