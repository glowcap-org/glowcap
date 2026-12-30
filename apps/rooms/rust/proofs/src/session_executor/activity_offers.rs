//! Scalar offers acquire the original recipe through its exact arrival source.
use super::*;
use rooms_application::{
	archive::ShareKind,
	content::session::workspace::{Invitation, InvitationAuthority, ReceivedArchive},
	fields::Text,
};
use rooms_glowcap::client::workspace::Workspace;

const IDENTITY: &str = "manager-identity";
/// Every way into the one room these offers are for.
fn one_room(verb: Option<&str>, _: &[Argument]) -> std::result::Result<Argument, String> {
	Ok(match verb {
		Some("managedRoomIdentity") => IDENTITY.into(),
		Some("membershipKind") => "participant".into(),
		_ => Argument::Void,
	})
}

pub(super) async fn run(host: &Host, exporter: &Host, owner: &managed::Session<Platform>, source: &Ref, inbox: &Ref) {
	let workspace = Workspace::local(host.clone(), Platform::default(), source.clone());
	let original = workspace.snapshot().await.unwrap();
	let terms = rooms_glowcap::policy::descriptor()
		.unwrap()
		.value_for_kind(
			session::KIND,
			&session::SUPPORTED
				.iter()
				.filter(|permission| **permission != rooms_application::content::permissions::Permission::ShareCustody)
				.map(|permission| permission.key())
				.collect::<Vec<_>>(),
			&[],
		)
		.unwrap();
	let (other, _) = owner.derive(terms, 0, ControlPowers::default()).await.unwrap();
	let other = Workspace::local(host.clone(), Platform::default(), other);
	let locator = glowcap::Locator::bare("tcp", "127.0.0.1:9147");
	exporter
		.publish("offered-archive", || {
			Box::new(|verb, _| {
				let verb = verb.ok_or("fixture requires a method")?;
				assert_eq!(verb, "read");
				Ok(Argument::Void)
			})
		})
		.unwrap();
	for publication in ["offered-room", "held-room"] {
		exporter.publish(publication, || Box::new(one_room)).unwrap();
	}
	let held_uri = glowcap::format_sturdyref(&locator, b"held-room", glowcap::CaptpVersion::V1_0).unwrap();
	let held = host.enliven(&held_uri).await.unwrap();
	for (index, (archive, hand, publication)) in [
		(true, false, "offered-archive"),
		(false, false, "offered-room"),
		(false, true, "offered-room"),
	]
	.into_iter()
	.enumerate()
	{
		let cursor = owner.activity().token(owner.activity().cursor()).unwrap();
		let uri = glowcap::format_sturdyref(&locator, publication.as_bytes(), glowcap::CaptpVersion::V1_0).unwrap();
		if archive {
			exporter
				.send(
					inbox,
					rooms_application::direct::OFFER_ARCHIVE,
					&[
						"directory".into(),
						"direct".into(),
						"direct".into(),
						uri.as_str().into(),
					],
				)
				.await
				.unwrap();
		} else if hand {
			let room = exporter.spawn(one_room).unwrap();
			exporter
				.send(
					inbox,
					rooms_application::direct::HAND_ROOM,
					&["garden".into(), room.into()],
				)
				.await
				.unwrap();
		} else {
			exporter
				.send(
					inbox,
					rooms_application::direct::OFFER_ROOM,
					&["garden".into(), uri.as_str().into()],
				)
				.await
				.unwrap();
		}
		let reader = workspace.activity_reader().await.unwrap();
		let event: serde_json::Value = serde_json::from_str(&reader.read(&cursor, false).await.unwrap()).unwrap();
		let token = event["cursor"].as_str().unwrap();
		let destination = requests::coordinate(
			if archive {
				custody::Role::ArchiveAccess
			} else {
				custody::Role::RoomAccess
			},
			96 + index as u64 * 2,
		);
		let origin = requests::coordinate(custody::Role::SessionAccess, 97 + index as u64 * 2);
		assert_eq!(event["incoming"], if archive { "archiveAccess" } else { "roomAccess" });
		assert!(
			!event["data"].as_str().unwrap().contains(&uri),
			"presentation carries no bearer recipe"
		);
		let mut intent = original.intent.clone();
		if archive {
			intent.archive_shares = List::new(vec![ReceivedArchive {
				id: Text::new("durable-arrival".into()).unwrap(),
				channel: intent.conversations.as_slice()[0].id().clone(),
				directory: Text::new("directory".into()).unwrap(),
				kind: ShareKind::Direct,
				conversation: Some(Text::new("direct".into()).unwrap()),
				from: Text::new("peer".into()).unwrap(),
				access: destination.key.retag(),
				source: origin.key.retag(),
				durable: true,
			}])
			.unwrap();
		} else {
			intent.invitations = List::new(vec![Invitation {
				id: Text::new("room-arrival".into()).unwrap(),
				directory: Text::new("directory".into()).unwrap(),
				authority: InvitationAuthority::RoomAccess(destination.key.retag()),
				source: Some(origin.key.retag()),
				label: Text::new("garden".into()).unwrap(),
				from: Text::new("peer".into()).unwrap(),
			}])
			.unwrap();
		}
		let wrong = requests::coordinate(custody::Role::ArchiveControl, 96);
		assert!(
			workspace
				.prepare_activity_acquisition(
					token,
					wrong,
					Some(origin),
					workspace.snapshot().await.unwrap().revision,
					&[],
					&intent
				)
				.await
				.unwrap()
				.submit()
				.await
				.is_err()
		);
		assert!(
			other
				.prepare_activity_acquisition(
					token,
					destination,
					Some(origin),
					workspace.snapshot().await.unwrap().revision,
					&[],
					&intent
				)
				.await
				.is_err(),
			"a sibling source cannot acquire the arrival recipe"
		);
		let acquisition = workspace
			.prepare_activity_acquisition(
				token,
				destination,
				Some(origin),
				workspace.snapshot().await.unwrap().revision,
				&[],
				&intent,
			)
			.await
			.unwrap();
		acquisition.submit().await.unwrap_or_else(|error| {
			panic!(
				"incoming acquisition (archive={archive}, hand={hand}): {error:?}; {:?}",
				host.take_failures()
			)
		});
		acquisition.submit().await.unwrap();
		if hand {
			assert_eq!(
				workspace.custody_recipe(destination).await.unwrap(),
				None,
				"handed live custody has no durable recipe"
			);
		} else {
			assert_eq!(
				workspace.custody_recipe(destination).await.unwrap().as_deref(),
				Some(uri.as_str())
			);
		}
		assert!(
			other.custody_recipe(destination).await.is_err(),
			"recipe disclosure needs ShareCustody"
		);
		assert!(
			workspace
				.custody_recipe(requests::coordinate(custody::Role::SessionAccess, 98))
				.await
				.is_err(),
			"unselected private fields have no public recipe"
		);
		assert!(
			workspace
				.custody_recipe(requests::coordinate(custody::Role::DirectAccess, 96))
				.await
				.is_err(),
			"live fields cannot disclose durable recipes"
		);
		let wrong_generation = custody::Coordinate {
			role: destination.role,
			key: custody::FieldKey::new(
				destination.key.slot(),
				NonZeroU64::new(destination.key.generation().get() + 1).unwrap(),
			),
		};
		assert!(
			workspace.custody_recipe(wrong_generation).await.is_err(),
			"a slot cannot disclose another generation"
		);
		assert!(
			workspace.custody_recipe(wrong).await.is_err(),
			"the same key under another role is not selected authority"
		);
		if archive {
			let retained = workspace.archive_reader(destination, false).await.unwrap();
			host.send(&retained, "read", &[]).await.unwrap();
		} else {
			// The room is held already, by a seat that posts and an older link.
			// Its row takes the newer link up, so it can come back by it, and
			// keeps its own over a room handed over live.
			let link = requests::coordinate(custody::Role::RoomAccess, 110 + index as u64);
			let seat = requests::coordinate(custody::Role::RoomSeat, 110 + index as u64);
			owner.import(link, held.clone(), Some(held_uri.clone())).await.unwrap();
			owner.import(seat, held.clone(), None).await.unwrap();
			let row = serde_json::json!({"kind":"room", "id":"held", "directory":"directory", "name":"garden", "access":link.key, "control":null, "seat":seat.key, "seatKind":"participant", "identity":IDENTITY, "reconnect":"requested", "standing":null, "draft":""});
			let mut standing = intent.clone();
			let row = serde_json::from_str(&row.to_string()).unwrap();
			standing.conversations.try_push(row).ok().unwrap();
			owner.replace_workspace(&standing).await.unwrap();
			// The link the room is held by already changes nothing about it.
			let again = requests::coordinate(custody::Role::RoomAccess, 120 + index as u64);
			let staged = serde_json::json!({"kind":"room", "id":"staged", "directory":"elsewhere", "name":"garden", "access":again.key, "reconnect":"requested", "standing":null, "draft":""});
			let mut pasted = standing.clone();
			let staged = serde_json::from_str(&staged.to_string()).unwrap();
			pasted.conversations.try_push(staged).ok().unwrap();
			let mut imports = vec![rooms_glowcap::client::workspace::Import {
				coordinate: again,
				reference: held.clone(),
				uri: Some(held_uri.clone()),
			}];
			workspace
				.resolve_imported_rooms(&mut imports, &mut pasted)
				.await
				.unwrap();
			assert!(imports.is_empty(), "a link the room is held by was imported again");
			assert!(pasted.room("staged").is_none());
			assert_eq!(pasted.room("held").unwrap().access, Some(link.key.retag()));
			let (change, opened) = workspace.prepare_invited_room("room-arrival").await.unwrap();
			change.submit().await.unwrap();
			assert_eq!(opened.text().as_str(), Some("held"));
			let taken = workspace.snapshot().await.unwrap().intent;
			assert!(taken.invitations.is_empty());
			let expected = if hand { link } else { destination };
			assert_eq!(taken.room("held").unwrap().access, Some(expected.key.retag()));
		}
		owner.replace_workspace(&original.intent).await.unwrap();
		assert!(
			workspace.custody_recipe(destination).await.is_err(),
			"retained but unselected custody has no public recipe"
		);
	}
	assert!(exporter.unpublish("offered-archive").unwrap());
	assert!(exporter.unpublish("offered-room").unwrap());
	assert!(exporter.unpublish("held-room").unwrap());
}
