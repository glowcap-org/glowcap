//! An empty room is deleted, and a restarted server holds each one.
use super::{
	history_forget::{Peer, read_document, room_history},
	*,
};
use rooms_application::{directory::creation::RecoveryKey, room::policy::RoomPolicy, server::rooms::seat_held_ms};
use rooms_glowcap::client::room::{Messages, Room};
use rooms_platform::HostPlatform;

/// A private room with a kept line, and its one member.
async fn den(peer: &Peer, key: &RecoveryKey) -> (Room<HostPlatform>, Messages) {
	let opened = peer
		.directory
		.open_managed("Den", RoomPolicy::Private, key)
		.await
		.unwrap();
	let (den, messages) = peer.seat(opened.room).await;
	assert!(den.say("a private line").await.unwrap().is_some());
	(den, messages)
}

/// How long the operator reads that the room has left, or none when the
/// inventory holds no such room or nothing is running out.
async fn left(peer: &Peer, key: &RecoveryKey) -> Option<i64> {
	let op = peer.session.fetch(&peer.running.capabilities[0].swiss).await.unwrap();
	let (_, pages) = whole(&peer.session.send(&op, "operatorSnapshot", &[]).await.unwrap());
	let (_, rows, _) = &pages["stewardships"];
	let row = rows.iter().find(|row| text(row, 0) == key.as_str())?;
	matches!(row[8], Argument::Integer(_)).then(|| int(row, 8))
}

#[tokio::test]
async fn the_last_member_leaving_deletes_a_private_room_and_its_messages() {
	rooms_testing::local_set::run_within(Duration::from_secs(30), async {
		let root = Scratch::create("vacated-room");
		let key = RecoveryKey::from_entropy([57; 16]);
		let peer = Peer::start(&root, true).await;
		let (den, _messages) = den(&peer, &key).await;
		assert_eq!(read_document(&root).managed_rooms.as_slice().len(), 1);
		den.leave().await.unwrap();
		while room_history(&root, &key).exists() || !read_document(&root).managed_rooms.as_slice().is_empty() {
			tokio::time::sleep(Duration::from_millis(5)).await;
		}
		peer.stop().await;
	})
	.await;
}

/// A public room anybody opened by name. Its subject and its kept lines go
/// with the last member.
#[tokio::test]
async fn the_last_member_leaving_deletes_a_public_room_and_its_messages() {
	rooms_testing::local_set::run_within(Duration::from_secs(30), async {
		let root = Scratch::create("vacated-public-room");
		let peer = Peer::start(&root, true).await;
		let (garden, _messages) = peer.seat(peer.directory.open("Garden").await.unwrap()).await;
		garden.say("a public line").await.unwrap();
		let subject = rooms_application::room::subject::Subject::new("roses".into(), None).unwrap();
		garden.set_subject(&subject).await.unwrap();
		let kept = root.join("history").join("%23garden.jsonl");
		while !kept.exists() || read_document(&root).subjects.as_slice().is_empty() {
			tokio::time::sleep(Duration::from_millis(5)).await;
		}
		garden.leave().await.unwrap();
		while kept.exists() || !read_document(&root).subjects.as_slice().is_empty() {
			tokio::time::sleep(Duration::from_millis(5)).await;
		}
		peer.stop().await;
	})
	.await;
}

#[tokio::test]
async fn a_restarted_server_holds_a_private_room_for_its_members() {
	rooms_testing::local_set::run_within(Duration::from_secs(30), async {
		let root = Scratch::create("held-room");
		let key = RecoveryKey::from_entropy([58; 16]);
		let peer = Peer::start(&root, true).await;
		let (room, _messages) = den(&peer, &key).await;
		assert_eq!(left(&peer, &key).await, None);
		drop(room);
		peer.stop().await;
		let peer = Peer::start(&root, true).await;
		let waits = left(&peer, &key).await.expect("the restarted server holds the room");
		assert!(
			waits > 0 && waits <= seat_held_ms(RoomPolicy::Private) as i64,
			"{waits}"
		);
		let opened = peer
			.directory
			.open_managed("Den", RoomPolicy::Private, &key)
			.await
			.unwrap();
		let (back, _messages) = peer.seat(opened.room).await;
		assert_eq!(back.history().await.unwrap()[0].text, "a private line");
		assert_eq!(left(&peer, &key).await, None);
		peer.stop().await;
	})
	.await;
}
