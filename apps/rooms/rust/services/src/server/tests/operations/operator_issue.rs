//! A manager link the operator issues for a managed room, revokes, and issues
//! again, and the room forgotten with it.
use super::operator::manager_cell;
use super::*;

#[tokio::test]
async fn rooms_server_operator_issues_a_manager_link_for_a_managed_room() {
	rooms_testing::local_set::run_within(Duration::from_secs(30), managed_issue()).await;
}

async fn managed_issue() {
	use rooms_application::{directory::creation::RecoveryKey, room::policy::RoomPolicy};
	use rooms_glowcap::client::{Client, directory::Directory};
	let temp = Scratch::create("server");
	let running = start_with(temp.to_path_buf(), tcp(), Asked::parse("operator").unwrap()).await;
	let swiss = running.capabilities[0].swiss.clone();
	let runtime = runtime().await;
	let dial = glowcap::parse_locator(&running.location).unwrap();
	let session = runtime.connect(&dial, ConnectOptions::default()).await.unwrap();
	let op = session.fetch(&swiss).await.unwrap();
	let directory = Directory::fetch(Client::new(session.borrowed(), rooms_platform::HostPlatform))
		.await
		.unwrap();
	directory
		.open_managed("Vault", RoomPolicy::Open, &RecoveryKey::from_entropy([43; 16]))
		.await
		.unwrap();
	let (_, pages) = whole(&session.send(&op, "operatorSnapshot", &[]).await.unwrap());
	let id = pages["stewardships"]
		.1
		.iter()
		.find(|row| text(row, 1) == "Vault")
		.map(|row| text(row, 0).to_string())
		.expect("the managed room is a stewardship row");
	let name = [Argument::String(id)];
	let held = pages["stewardships"]
		.1
		.iter()
		.find(|row| text(row, 1) == "Vault")
		.unwrap();
	assert!(matches!(&held[5], Argument::String(link) if link.starts_with("ocapn://")));
	assert_eq!(held[7], Argument::Integer(0), "nobody has joined it");
	assert_eq!(
		manager_cell(&session.send(&op, "revokeManager", &name).await.unwrap()),
		None
	);
	let first = manager_cell(&session.send(&op, "issueManager", &name).await.unwrap())
		.expect("issuing answers the manager link");
	assert!(first.starts_with("ocapn://"));
	let token = rooms_glowcap::routes::authority_token(&first).unwrap().unwrap();
	let revoke = ["manager".into(), token.into()];
	assert!(matches!(
		session.send(&op, "revokeRoomAuthority", &revoke).await.unwrap(),
		Argument::Void
	));
	let second = manager_cell(&session.send(&op, "issueManager", &name).await.unwrap())
		.expect("a second issue answers the manager link");
	assert_ne!(first, second);
	// A confirmation still showing the first link must leave the new one live.
	assert!(session.send(&op, "revokeRoomAuthority", &revoke).await.is_err());
	let manager = session.enliven(&second).await.unwrap();
	assert!(session.send(&manager, "governs", &[]).await.is_ok());
	assert!(
		refused(&session, &op, "issueManager", &[Argument::String("nowhere".into())])
			.await
			.contains("no-such-room")
	);
	// Forgetting the room takes its row, its manager link, and its name.
	assert!(matches!(
		session.send(&op, "forgetRoom", &name).await.unwrap(),
		Argument::Void
	));
	assert!(session.send(&manager, "governs", &[]).await.is_err());
	let (_, pages) = whole(&session.send(&op, "operatorSnapshot", &[]).await.unwrap());
	assert!(
		pages["stewardships"].1.iter().all(|row| text(row, 1) != "Vault"),
		"a forgotten room has no row"
	);
	assert!(
		refused(&session, &op, "forgetRoom", &name)
			.await
			.contains("no-such-room")
	);
	directory
		.open_managed("Vault", RoomPolicy::Open, &RecoveryKey::from_entropy([44; 16]))
		.await
		.expect("the forgotten room's name is free");
	directory
		.open_managed("Attic", RoomPolicy::Open, &RecoveryKey::from_entropy([45; 16]))
		.await
		.unwrap();
	// A room that cannot be saved as forgotten ends the batch, since the next
	// cannot be saved either.
	let standing = async || {
		let (_, pages) = whole(&session.send(&op, "operatorSnapshot", &[]).await.unwrap());
		pages["stewardships"]
			.1
			.iter()
			.map(|row| [text(row, 0).to_string(), text(row, 3).to_string()])
			.collect::<Vec<_>>()
	};
	let rooms = standing().await;
	assert_eq!(rooms.len(), 2);
	let state = temp.to_path_buf();
	let away = state.with_extension("parked");
	std::fs::rename(&state, &away).unwrap();
	let chosen = serde_json::to_string(&rooms).unwrap();
	let stopped = session
		.send(&op, "operatorRetireChosen", &["stewardships".into(), chosen.into()])
		.await;
	std::fs::rename(&away, &state).unwrap();
	let stopped = cells(&stopped.unwrap());
	assert_eq!((int(&stopped, 0), int(&stopped, 1)), (0, 2), "{stopped:?}");
	assert!(!text(&stopped, 2).is_empty());
	assert_eq!(standing().await, rooms);
}
