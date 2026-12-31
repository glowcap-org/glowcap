//! A bridged channel listed in another directory: a member there takes a seat
//! at the room's own server and speaks on IRC through it.
use super::{cap, link, member, peer};
use crate::server::{Asked, tests::*};
use glowcap::{Argument, ConnectOptions, PendingWork};
use rooms_application::room::authority::{MANAGED_IDENTITY, ROOM_IDENTITY, room_identity};
use rooms_testing::scratch::Scratch;
use std::time::Duration;

#[tokio::test]
async fn a_member_of_another_directory_joins_a_bridged_room_listed_there() {
	rooms_testing::local_set::run_within(Duration::from_secs(60), async {
		let mut irc = peer::start().await;
		let (source_state, listing_state) = (Scratch::create("server"), Scratch::create("server"));
		let source = start_with(source_state.to_path_buf(), tcp(), Asked::parse("irc").unwrap()).await;
		let listing = start_with(listing_state.to_path_buf(), tcp(), Asked::parse("peering").unwrap()).await;
		let source_at = glowcap::parse_locator(&source.location).unwrap();
		let listing_at = glowcap::parse_locator(&listing.location).unwrap();

		let operator = runtime().await;
		let at_source = operator.connect(&source_at, ConnectOptions::default()).await.unwrap();
		irc.bridge(&at_source, &source.capabilities[0].swiss).await;
		let directory = at_source.fetch("directory").await.unwrap();
		let entrance = at_source.send(&directory, "enter", &["net/#a".into()]).await.unwrap();
		let saved = at_source.send(&cap(entrance), "link", &[]).await.unwrap();
		let saved = glowcap::parse_sturdyref(saved.as_str().unwrap(), glowcap::CaptpVersion::V1_0).unwrap();
		let token = std::str::from_utf8(&saved.swissnum).unwrap();
		let room = at_source.fetch(token).await.unwrap();

		let at_listing = operator.connect(&listing_at, ConnectOptions::default()).await.unwrap();
		let peering = at_listing.fetch(&listing.capabilities[0].swiss).await.unwrap();
		let published = ["net/#a".into(), Argument::Reference(room)];
		let lease = cap(at_listing
			.send(&peering, "publishDurableRoom", &published)
			.await
			.unwrap());
		at_listing.send(&lease, "ready", &[]).await.unwrap();

		let visitor = runtime().await;
		let visiting = visitor.connect(&listing_at, ConnectOptions::default()).await.unwrap();
		let there = visiting.fetch("directory").await.unwrap();
		let listed = visiting
			.send(&there, rooms_application::directory::LIST, &[])
			.await
			.unwrap();
		let rows = rooms_application::directory::page(&rooms_glowcap::Value(&listed))
			.unwrap()
			.rooms;
		let publication = rows[0].id.text().as_str().unwrap().to_owned();
		let inbox = visiting.spawn(|_, _| Ok(Argument::Void)).unwrap();
		let entrance = cap(visiting
			.send(
				&there,
				rooms_application::directory::creation::SUBSCRIBE_PUBLICATION,
				&[publication.into(), "carol".into(), inbox.clone().into()],
			)
			.await
			.unwrap());
		let seat = member(
			visiting
				.send(&entrance, "subscribe", &["carol".into(), inbox.into()])
				.await
				.unwrap(),
		);
		// The way in and the seat say they are one room, so a session that takes
		// the room's link while seated there does not sit down twice.
		let same = visiting.send(&entrance, MANAGED_IDENTITY, &[]).await.unwrap();
		assert_eq!(visiting.send(&seat, MANAGED_IDENTITY, &[]).await.unwrap(), same);
		assert_eq!(
			visiting.send(&seat, ROOM_IDENTITY, &[]).await.unwrap().as_str(),
			Some(room_identity(token).unwrap().as_str())
		);
		link(&visiting, &seat, "carol").await;
		visiting
			.send(&seat, "post", &["hello from elsewhere".into()])
			.await
			.unwrap();
		let (nick, heard) = irc.heard.recv().await.unwrap();
		assert_eq!((nick.as_str(), heard[1].as_str()), ("carol", "hello from elsewhere"));

		for session in [visiting, at_listing, at_source] {
			session.close(PendingWork::Cancel).await.unwrap();
		}
		for running in [source, listing] {
			running.stop.send(()).unwrap();
			running.task.await.unwrap().unwrap();
		}
		for runtime in [visitor, operator] {
			runtime.close(PendingWork::Cancel).await.unwrap();
		}
		irc.stop().await;
	})
	.await;
}
