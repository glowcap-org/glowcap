//! The production directory authorizes one exact publication across connections.
use super::*;
use glowcap::{Argument, Ref};
use rooms_application::{directory::creation::SUBSCRIBE_PUBLICATION, room::membership::STEP_OUT};
use rooms_testing::scratch::Scratch;

async fn named(directory: &Directory<HostPlatform>, name: &str) -> Vec<rooms_application::directory::RoomInfo> {
	let reply = directory
		.client()
		.session()
		.send(
			directory.reference(),
			rooms_application::directory::NAMED,
			&[name.into()],
		)
		.await
		.unwrap();
	rooms_application::directory::rooms(&rooms_glowcap::Value(&reply)).unwrap()
}

/// Each attempt provides a fresh inbox, including a retry on the same connection.
async fn subscribe_reader(directory: &Directory<HostPlatform>, publication: &str) -> glowcap::Result<Ref> {
	let session = directory.client().session();
	let inbox = session.spawn(|_, _| Ok(Argument::Void)).unwrap();
	let result = session
		.send(
			directory.reference(),
			SUBSCRIBE_PUBLICATION,
			&[publication.into(), "Reader".into(), inbox.into()],
		)
		.await?;
	Ok(Ref::try_from(&result.as_list().unwrap()[0]).unwrap())
}

/// A public room holds its name from the moment it opens, before its opener
/// enters, so whoever lost the race to open it finds it by that name and goes in.
#[tokio::test]
async fn an_opened_room_is_named_before_its_opener_enters() {
	rooms_testing::local_set::run_within(Duration::from_secs(20), async {
		let temp = Scratch::create("server");
		let running = super::super::start_with(
			temp.to_path_buf(),
			tcp(),
			crate::server::Asked::parse("operator").unwrap(),
		)
		.await;
		let locator = glowcap::parse_locator(&running.location).unwrap();
		let opener_runtime = runtime().await;
		let opener = Directory::fetch(Client::new(
			opener_runtime
				.connect(&locator, ConnectOptions::default())
				.await
				.unwrap(),
			HostPlatform,
		))
		.await
		.unwrap();
		let racer_runtime = runtime().await;
		let racer = Client::new(
			racer_runtime
				.connect(&locator, ConnectOptions::default())
				.await
				.unwrap(),
			HostPlatform,
		);
		let directory = Directory::fetch(racer.clone()).await.unwrap();
		let _unentered = opener.open("Orchard").await.unwrap();
		let lost = directory.open("Orchard").await.unwrap_err();
		assert!(lost.to_string().contains("already exists"), "{lost}");
		assert!(
			directory.list(None).await.unwrap().rooms.is_empty(),
			"nobody occupies it yet"
		);
		let entry = named(&directory, "orchard").await.remove(0);
		let entrance = directory
			.enter_publication(entry.id.text().as_str().unwrap())
			.await
			.unwrap();
		let (room, _, _, _) = join(&racer, entrance, "Racer").await;
		room.leave().await.unwrap();
		closing_tolerated(racer_runtime.close(PendingWork::Cancel).await);
		closing_tolerated(opener_runtime.close(PendingWork::Cancel).await);
		running.stop.send(()).unwrap();
		running.task.await.unwrap().unwrap();
	})
	.await;
}

#[tokio::test]
async fn named_managed_publication_reopens_without_members_and_fences_policy_replacement() {
	rooms_testing::local_set::run_within(Duration::from_secs(20), dormant()).await;
}
/// A client on a connection of its own, for a visitor who goes offline. The
/// room outlives them, because their seat is held.
async fn visitor(location: &str) -> Client<HostPlatform> {
	let locator = glowcap::parse_locator(location).unwrap();
	let connected = runtime().await.connect(&locator, ConnectOptions::default()).await;
	Client::new(connected.unwrap(), HostPlatform)
}
async fn go_offline(client: Client<HostPlatform>) {
	closing_tolerated(client.session().close(PendingWork::Cancel).await);
}
async fn dormant() {
	let temp = Scratch::create("server");
	let running = super::super::start_with(
		temp.to_path_buf(),
		tcp(),
		crate::server::Asked::parse("operator").unwrap(),
	)
	.await;
	let locator = glowcap::parse_locator(&running.location).unwrap();
	let peer = runtime().await;
	let client = Client::new(
		peer.connect(&locator, ConnectOptions::default()).await.unwrap(),
		HostPlatform,
	);
	let directory = Directory::fetch(client.clone()).await.unwrap();
	let keeper = visitor(&running.location).await;
	let orchard = Directory::fetch(keeper.clone())
		.await
		.unwrap()
		.open("Orchard")
		.await
		.unwrap();
	let _joined = join(&keeper, orchard, "Keeper").await;
	let operator = client.session().fetch(&running.capabilities[0].swiss).await.unwrap();
	client
		.session()
		.send(&operator, "giveSteward", &["Orchard".into()])
		.await
		.unwrap();
	let ordinary = named(&directory, "ORCHARD").await.remove(0);
	let ordinary_id = ordinary.id.text().as_str().unwrap().to_owned();
	go_offline(keeper).await;
	assert_eq!(named(&directory, "Orchard").await[0].id, ordinary.id);
	let reader = visitor(&running.location).await;
	let orchard = Directory::fetch(reader.clone())
		.await
		.unwrap()
		.enter_publication(&ordinary_id)
		.await
		.unwrap();
	let (linked, _, _, _) = join(&reader, orchard, "Reader").await;
	assert_eq!(linked.kind().unwrap(), MembershipKind::Participant);
	go_offline(reader).await;
	let managed = directory
		.open_managed("Quiet", RoomPolicy::Moderated, &RecoveryKey::from_entropy([12; 16]))
		.await
		.unwrap();
	assert!(
		directory.list(None).await.unwrap().rooms.is_empty(),
		"no occupancy before subscription"
	);
	let entry = named(&directory, "QUIET").await.remove(0);
	let publication = entry.id.text().as_str().unwrap().to_owned();
	assert_eq!(
		entry.offers,
		rooms_application::fields::Nullable::Value(MembershipKind::Observer)
	);
	let seat = subscribe_reader(&directory, &publication).await.unwrap();
	assert_eq!(
		client
			.session()
			.send(&seat, "membershipKind", &[])
			.await
			.unwrap()
			.as_str(),
		Some("observer")
	);
	assert_eq!(
		client
			.session()
			.send(&seat, rooms_application::bridge::ASK, &[])
			.await
			.unwrap(),
		Argument::Void,
		"a room with no bridge has no form"
	);
	// The seat says which room it is in: the same manager identity its entrance
	// gives, and the room identity a steward governs, derived from the room
	// link. A member who came in by name proves handed links against it.
	let entrance = directory.enter_publication(&publication).await.unwrap();
	let seat_manager = client.session().send(&seat, "managedRoomIdentity", &[]).await.unwrap();
	let entrance_manager = client
		.session()
		.send(&entrance, "managedRoomIdentity", &[])
		.await
		.unwrap();
	assert!(!seat_manager.as_str().unwrap().is_empty());
	assert_eq!(seat_manager.as_str(), entrance_manager.as_str());
	let seat_room = client.session().send(&seat, "roomIdentity", &[]).await.unwrap();
	let link = glowcap::parse_sturdyref(&managed.room_link, glowcap::CaptpVersion::V1_0).unwrap();
	let expected =
		rooms_application::room::authority::room_identity(core::str::from_utf8(&link.swissnum).unwrap()).unwrap();
	assert_eq!(seat_room.as_str(), Some(expected.as_str()));
	client.session().send(&seat, STEP_OUT, &[]).await.unwrap();
	for verb in ["managedRoomIdentity", "roomIdentity"] {
		assert!(
			client.session().send(&seat, verb, &[]).await.is_err(),
			"{verb} answers only while the membership stands"
		);
	}
	assert!(directory.list(None).await.unwrap().rooms.is_empty());
	assert_eq!(named(&directory, "Quiet").await[0].id, entry.id);
	let manager = managed.manager_link;
	closing_tolerated(peer.close(PendingWork::Cancel).await);
	running.stop.send(()).unwrap();
	running.task.await.unwrap().unwrap();
	let running = start(temp.to_path_buf(), tcp()).await;
	let peer = runtime().await;
	let locator = glowcap::parse_locator(&running.location).unwrap();
	let saved = glowcap::parse_sturdyref(&manager, glowcap::CaptpVersion::V1_0).unwrap();
	let manager = glowcap::format_sturdyref(&locator, &saved.swissnum, glowcap::CaptpVersion::V1_0).unwrap();
	let client = Client::new(
		peer.connect(&locator, ConnectOptions::default()).await.unwrap(),
		HostPlatform,
	);
	let directory = Directory::fetch(client.clone()).await.unwrap();
	assert_eq!(named(&directory, "Orchard").await[0].id, ordinary.id);
	let reader = visitor(&running.location).await;
	let orchard = Directory::fetch(reader.clone())
		.await
		.unwrap()
		.enter_publication(&ordinary_id)
		.await
		.unwrap();
	let (_linked, _, _, _) = join(&reader, orchard, "Reader").await;
	go_offline(reader).await;
	assert_eq!(named(&directory, "Quiet").await[0].id, entry.id);
	let (room, _lines, _, _) = join(
		&client,
		directory.enter_publication(&publication).await.unwrap(),
		"Reader",
	)
	.await;
	assert_eq!(room.kind().unwrap(), MembershipKind::Observer);
	let manager = Manager::take(&client, room.reference(), &manager).await.unwrap();
	manager.set_policy(RoomPolicy::Open, "Quiet").await.unwrap();
	assert!(directory.enter_publication(&publication).await.is_err());
	let successor = named(&directory, "Quiet").await.remove(0);
	assert_ne!(successor.id, entry.id);
	assert_eq!(
		successor.offers,
		rooms_application::fields::Nullable::Value(MembershipKind::Participant)
	);
	manager.set_policy(RoomPolicy::Private, "Quiet").await.unwrap();
	assert!(named(&directory, "Quiet").await.is_empty());
	assert!(
		directory
			.enter_publication(successor.id.text().as_str().unwrap())
			.await
			.is_err()
	);
	closing_tolerated(peer.close(PendingWork::Cancel).await);
	running.stop.send(()).unwrap();
	running.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn public_membership_reopens_exact_publication_and_refuses_same_name_replacement() {
	rooms_testing::local_set::run_within(Duration::from_secs(20), journey()).await;
}
async fn journey() {
	let temp = Scratch::create("server");
	let running = start(temp.to_path_buf(), tcp()).await;
	let locator = glowcap::parse_locator(&running.location).unwrap();
	let alice_runtime = runtime().await;
	let alice = Client::new(
		alice_runtime
			.connect(&locator, ConnectOptions::default())
			.await
			.unwrap(),
		HostPlatform,
	);
	let directory = Directory::fetch(alice.clone()).await.unwrap();
	let entrance = directory.open("Public recovery").await.unwrap();
	let (alice_room, _lines, _, _) = join(&alice, entrance, "Alice").await;
	let publication = directory
		.list(None)
		.await
		.unwrap()
		.rooms
		.remove(0)
		.id
		.text()
		.as_str()
		.unwrap()
		.to_owned();
	// A fresh connection uses the original directory/publication witness; no
	// accepted visit or room capability survives between these connections.
	for late in [false, true] {
		let reader_runtime = runtime().await;
		let reader = Client::new(
			reader_runtime
				.connect(&locator, ConnectOptions::default())
				.await
				.unwrap(),
			HostPlatform,
		);
		let directory = Directory::fetch(reader.clone()).await.unwrap();
		// Discard the first seat or delay its leave until after the retry.
		// Count before disconnecting so cleanup cannot hide an extra seat.
		let occupants = async || {
			named(&directory, "Public recovery").await[0]
				.count
				.as_ref()
				.unwrap()
				.get()
		};
		let first = subscribe_reader(&directory, &publication).await.unwrap();
		let delayed = late.then_some(first);
		assert_eq!(occupants().await, 2);
		let seat = subscribe_reader(&directory, &publication).await.unwrap();
		assert_eq!(occupants().await, 2, "Alice and one Reader");
		if let Some(old) = delayed {
			reader.session().send(&old, "leave", &[]).await.unwrap();
		}
		reader.session().send(&seat, "membershipKind", &[]).await.unwrap();
		reader.session().send(&seat, "leave", &[]).await.unwrap();
		assert_eq!(occupants().await, 1, "only Alice remains");
		closing_tolerated(reader_runtime.close(PendingWork::Cancel).await);
	}
	alice_room.leave().await.unwrap();
	assert!(directory.list(None).await.unwrap().rooms.is_empty());
	let replacement = directory.open("Public recovery").await.unwrap();
	let (replacement_room, _replacement_lines, _, _) = join(&alice, replacement, "Alice").await;
	let current = directory
		.list(None)
		.await
		.unwrap()
		.rooms
		.remove(0)
		.id
		.text()
		.as_str()
		.unwrap()
		.to_owned();
	assert_ne!(publication, current);
	let old = subscribe_reader(&directory, &publication).await;
	assert!(
		old.is_err(),
		"a replaced public generation must not be found by its display name"
	);
	let seat = subscribe_reader(&directory, &current).await.unwrap();
	alice.session().send(&seat, "leave", &[]).await.unwrap();
	// The raw subscription replaced this connection's previous membership.
	assert!(replacement_room.say("retired seat").await.is_err());
	closing_tolerated(alice_runtime.close(PendingWork::Cancel).await);
	running.stop.send(()).unwrap();
	running.task.await.unwrap().unwrap();
}
