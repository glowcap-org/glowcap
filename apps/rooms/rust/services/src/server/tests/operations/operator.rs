//! The operator capability under real CapTP: the inventories whole and
//! paged under one revision, search and retirement, stewardship and
//! manager issue, exact room removal, disconnection, resets, and the watch
//! that hears every change.
use super::*;
use rooms_testing::scratch::Scratch;

#[tokio::test]
async fn rooms_server_operator_reads_inventories_and_acts_on_exact_rows() {
	rooms_testing::local_set::run_within(Duration::from_secs(60), operator()).await;
}

async fn operator() {
	use rooms_glowcap::client::{
		Client,
		directory::Directory,
		room::{Room, SubscribeOptions},
	};
	use std::{cell::RefCell, rc::Rc};
	let temp = Scratch::create("server");
	let running = start_with(temp.to_path_buf(), tcp(), Asked::parse("operator").unwrap()).await;
	let swiss = running.capabilities[0].swiss.clone();
	let runtime = runtime().await;
	let dial = glowcap::parse_locator(&running.location).unwrap();
	let session = runtime.connect(&dial, ConnectOptions::default()).await.unwrap();
	let op = session.fetch(&swiss).await.unwrap();

	// An ask holding the revision the lists stand at is held until they move.
	let (admitted, _) = whole(&session.send(&op, "operatorSnapshot", &[]).await.unwrap());
	let ask = |since: i64| session.send(&op, "operatorChangedSince", &[Argument::Integer(since)]);
	let mut held = Box::pin(ask(admitted).into_future());
	assert!(
		tokio::time::timeout(Duration::from_millis(200), &mut held)
			.await
			.is_err(),
		"an ask at the standing revision was answered"
	);
	// One behind is answered at once, and so is one from another lifetime.
	assert_eq!(ask(admitted - 1).await.unwrap(), Argument::Integer(admitted));
	assert_eq!(ask(admitted + 50).await.unwrap(), Argument::Integer(admitted));
	for bad in [vec![], vec![Argument::Integer(-1)], vec![Argument::String("1".into())]] {
		let refused = session.send(&op, "operatorChangedSince", &bad).await.unwrap_err();
		assert!(
			refused.to_string().contains("takes the revision its caller holds"),
			"{refused}"
		);
	}

	// A member in a room fills the inventories. Its own runtime, because one
	// Host keeps one session per partner.
	let member_runtime = super::runtime().await;
	let member_session = member_runtime.connect(&dial, ConnectOptions::default()).await.unwrap();
	let client = Client::new(member_session.borrowed(), rooms_platform::HostPlatform);
	let directory = Directory::fetch(client.clone()).await.unwrap();
	let garden = directory.open("garden").await.unwrap();
	let events = Rc::new(RefCell::new(Vec::<String>::new()));
	let noted = events.clone();
	let (room, mut messages) = Room::subscribe(
		client.clone(),
		garden,
		"alice",
		SubscribeOptions {
			voucher: None,
			on_event: Box::new(move |event| {
				if let rooms_glowcap::client::room::Event::Ended(reason) = event {
					noted.borrow_mut().push(reason.to_string());
				}
			}),
		},
	)
	.await
	.unwrap();
	assert!(room.bridge_form().await.unwrap().is_none());
	tokio::time::timeout(Duration::from_secs(5), messages.next())
		.await
		.expect("the roster in time")
		.expect("the room stayed open")
		.expect("the roster line");
	let moved = tokio::time::timeout(Duration::from_secs(5), held)
		.await
		.expect("the held ask heard the room change")
		.unwrap();
	assert!(
		matches!(moved, Argument::Integer(moved) if moved > admitted),
		"{moved:?}"
	);

	// The whole inventory, every category in order under one revision.
	let (revision, pages) = whole(&session.send(&op, "operatorSnapshot", &[]).await.unwrap());
	assert_eq!(
		pages.keys().cloned().collect::<Vec<_>>(),
		[
			"links",
			"references",
			"registrations",
			"rooms",
			"sessions",
			"stewardships",
			"trouble"
		]
	);
	let (_, rooms_rows, rooms_total) = &pages["rooms"];
	assert_eq!(*rooms_total, 1);
	let garden_row = &rooms_rows[0];
	assert_eq!(text(garden_row, 1), "local");
	assert_eq!(text(garden_row, 2), "garden");
	let members = rows(&garden_row[6]);
	assert_eq!(text(&members[0], 0), "alice");
	let garden_id = text(garden_row, 0).to_string();
	let (_, session_rows, session_total) = &pages["sessions"];
	assert_eq!(*session_total, 2);
	assert_eq!(session_rows.iter().filter(|row| boolean(row, 3)).count(), 1);
	let member_id = session_rows
		.iter()
		.find(|row| !boolean(row, 3))
		.map(|row| text(row, 0).to_string())
		.unwrap();
	let (_, reference_rows, _) = &pages["references"];
	assert!(
		reference_rows
			.iter()
			.any(|row| text(row, 1) == "membership" && text(row, 4) == "alice")
	);
	assert_eq!(pages["stewardships"].2, 1, "the live room is a stewardship row");
	assert!(matches!(pages["stewardships"].1[0][4], Argument::Void));

	// A line leaves every list as it was, so the revision stands and a
	// held ask stays held. An away word shows on the member's row, so it
	// moves and answers the ask.
	let mut held = Box::pin(ask(revision).into_future());
	room.say("hello").await.unwrap();
	let (after_line, _) = whole(&session.send(&op, "operatorSnapshot", &[]).await.unwrap());
	assert_eq!(after_line, revision, "a posted line moved the operator revision");
	assert!(
		tokio::time::timeout(Duration::from_millis(200), &mut held)
			.await
			.is_err(),
		"a posted line answered the held ask"
	);
	room.away("lunch").await.unwrap();
	let moved = tokio::time::timeout(Duration::from_secs(5), held)
		.await
		.expect("the held ask heard the away word")
		.unwrap();
	assert!(
		matches!(moved, Argument::Integer(moved) if moved > revision),
		"{moved:?}"
	);
	let (after_away, _) = whole(&session.send(&op, "operatorSnapshot", &[]).await.unwrap());
	assert!(after_away > revision, "an away word left the operator revision");
	room.away("").await.unwrap();
	let (revision, _) = whole(&session.send(&op, "operatorSnapshot", &[]).await.unwrap());
	assert!(
		revision > after_away,
		"a withdrawn away word left the operator revision"
	);

	// One page, cut by category, cursor, and limit, and the refusals.
	let page = cells(
		&session
			.send(
				&op,
				"operatorSnapshot",
				&[
					Argument::String("rooms".into()),
					Argument::String(String::new()),
					Argument::Integer(32),
				],
			)
			.await
			.unwrap(),
	);
	assert_eq!(int(&page, 0), revision);
	assert_eq!(page[1], Argument::Void);
	assert_eq!(int(&page, 3), 1);
	// A list longer than its page names where the next one starts, and that
	// page holds the rows after it.
	let sessions = |cursor: &str| {
		let args = [
			Argument::String("sessions".into()),
			Argument::String(cursor.into()),
			Argument::Integer(1),
		];
		let (session, op) = (&session, &op);
		async move { cells(&session.send(op, "operatorSnapshot", &args).await.unwrap()) }
	};
	let first = sessions("").await;
	let second = sessions(text(&first, 1)).await;
	assert_eq!(second[1], Argument::Void);
	assert_eq!((int(&first, 3), int(&second, 3)), (2, 2));
	let (first, second) = (rows(&first[2]), rows(&second[2]));
	assert_eq!((first.len(), second.len()), (1, 1));
	assert_ne!(text(&first[0], 0), text(&second[0], 0));
	for (cursor, why) in [
		(Argument::Integer(0), "operatorSnapshot takes"),
		(
			Argument::String("no cursor".into()),
			"operatorSnapshot cursor is invalid",
		),
		(Argument::String("3:ab".into()), "operatorSnapshot cursor is invalid"),
	] {
		let args = [Argument::String("sessions".into()), cursor, Argument::Integer(1)];
		let refusal = refused(&session, &op, "operatorSnapshot", &args).await;
		assert!(refusal.contains(why), "{refusal}");
	}
	assert!(
		refused(
			&session,
			&op,
			"operatorSnapshot",
			&[
				Argument::String("nope".into()),
				Argument::String(String::new()),
				Argument::Integer(32)
			],
		)
		.await
		.contains("operatorSnapshot category is unknown")
	);
	assert!(
		refused(
			&session,
			&op,
			"operatorSnapshot",
			&[
				Argument::String("rooms".into()),
				Argument::String(String::new()),
				Argument::Integer(33)
			],
		)
		.await
		.contains("operatorSnapshot limit is out of range")
	);
	assert!(
		refused(&session, &op, "nope", &[])
			.await
			.contains("Rooms operator has no method nope")
	);

	// Stewardship: issued, usable, revoked, and refused when nothing stands.
	let issued = cells(
		&session
			.send(&op, "giveSteward", &[Argument::String("garden".into())])
			.await
			.unwrap(),
	);
	assert_eq!(text(&issued, 0), "garden");
	let steward_link = text(&issued, 4).to_string();
	assert!(steward_link.starts_with("ocapn://"));
	let steward = session.enliven(&steward_link).await.unwrap();
	// A steward governs a room identity, the opaque name a room keeps
	// across its public names.
	assert!(matches!(
		session.send(&steward, "governs", &[]).await.unwrap(),
		Argument::String(identity) if !identity.is_empty()
	));
	let revoked = cells(
		&session
			.send(&op, "revokeSteward", &[Argument::String("garden".into())])
			.await
			.unwrap(),
	);
	assert!(matches!(revoked[4], Argument::Void));
	assert!(session.send(&steward, "governs", &[]).await.is_err());
	assert!(
		refused(&session, &op, "revokeSteward", &[Argument::String("garden".into())])
			.await
			.contains("not-steward")
	);
	assert!(
		refused(&session, &op, "giveSteward", &[Argument::String("nowhere".into())])
			.await
			.contains("no-such-room")
	);
	let overlong = "x".repeat(rooms_application::server::document::MAX_DURABLE_ROOM + 1);
	assert!(
		refused(&session, &op, "giveSteward", &[Argument::String(overlong)])
			.await
			.contains("room-too-long"),
		"a name past the limit is refused as too long, never as a missing room"
	);
	let management_identity = member_session
		.send(room.reference(), "managedRoomIdentity", &[])
		.await
		.unwrap();
	let manager = session.send(&op, "giveManager", &[management_identity]).await.unwrap();
	let manager = session.enliven(manager.as_str().unwrap()).await.unwrap();
	assert!(matches!(
		session.send(&manager, "governs", &[]).await.unwrap(),
		Argument::String(_)
	));
	let (_, pages) = whole(&session.send(&op, "operatorSnapshot", &[]).await.unwrap());
	let garden_stewardship = pages["stewardships"]
		.1
		.iter()
		.find(|row| text(row, 0) == "garden")
		.expect("the managed room is a stewardship row");
	assert!(
		matches!(&garden_stewardship[5], Argument::String(link) if link.starts_with("ocapn://")),
		"the issued manager link shows on the row"
	);
	let unmanaged = cells(
		&session
			.send(&op, "revokeManager", &[Argument::String("garden".into())])
			.await
			.unwrap(),
	);
	assert!(matches!(unmanaged[5], Argument::Void));
	assert!(session.send(&manager, "governs", &[]).await.is_err());
	assert!(
		refused(&session, &op, "revokeManager", &[Argument::String("garden".into())])
			.await
			.contains("no issued manager")
	);
	let by_name = [Argument::String("garden".into())];
	let first = manager_cell(&session.send(&op, "issueManager", &by_name).await.unwrap())
		.expect("issuing answers the manager link");
	assert!(first.starts_with("ocapn://"));
	assert_eq!(
		manager_cell(&session.send(&op, "revokeManager", &by_name).await.unwrap()),
		None
	);
	let second = manager_cell(&session.send(&op, "issueManager", &by_name).await.unwrap())
		.expect("a second issue answers the manager link");
	assert_ne!(first, second, "a revoked manager link is never reissued");

	// The links inventory holds the room link the stewardship made; revoking
	// it by name empties the inventory. The manager link stands on its own,
	// listed and revocable by name.
	let (_, pages) = whole(&session.send(&op, "operatorSnapshot", &[]).await.unwrap());
	assert_eq!(pages["links"].2, 1);
	session
		.send(&op, "revokeRoomLink", &[Argument::String("garden".into())])
		.await
		.unwrap();
	let (_, pages) = whole(&session.send(&op, "operatorSnapshot", &[]).await.unwrap());
	assert_eq!(pages["links"].2, 0);
	let standing = pages["stewardships"]
		.1
		.iter()
		.find(|row| text(row, 0) == "garden")
		.expect("a manager-only room keeps its row");
	assert!(matches!(&standing[5], Argument::String(link) if *link == second));
	assert_eq!(
		manager_cell(&session.send(&op, "revokeManager", &by_name).await.unwrap()),
		None
	);

	// The search counts every match and retires past its page; the room
	// goes by its exact id and its member hears why.
	let batch = cells(
		&session
			.send(
				&op,
				"operatorRetireMatching",
				&[
					Argument::String("rooms".into()),
					Argument::String("gar".into()),
					Argument::Integer(4),
				],
			)
			.await
			.unwrap(),
	);
	assert_eq!((int(&batch, 0), int(&batch, 1), text(&batch, 2)), (1, 0, ""));
	assert!(
		refused(&session, &op, "removeOperatorRoom", &[Argument::String(garden_id)])
			.await
			.contains("no longer present")
	);
	tokio::time::timeout(Duration::from_secs(5), async {
		// The stream drains to its end; the room's word arrives as the
		// ended event beside it.
		while let Ok(Some(_)) = messages.next().await {}
		while !events.borrow().iter().any(|reason| reason.contains("operator removed")) {
			tokio::time::sleep(Duration::from_millis(10)).await;
		}
	})
	.await
	.expect("the member heard the room end");
	drop(room);

	// Sessions: the operator's own stays; another goes.
	let own = session_rows
		.iter()
		.find(|row| boolean(row, 3))
		.map(|row| text(row, 0).to_string())
		.unwrap();
	assert!(
		refused(&session, &op, "disconnectSession", &[Argument::String(own)])
			.await
			.contains("is this operator")
	);
	session
		.send(&op, "disconnectSession", &[Argument::String(member_id)])
		.await
		.unwrap();
	tokio::time::timeout(Duration::from_secs(5), member_session.closed())
		.await
		.expect("the disconnected member's session ended")
		.ok();

	// A full reset retires rooms before it closes their peer sessions. The
	// terminal reason must survive that close rather than becoming transport loss.
	let reset_session = member_runtime.connect(&dial, ConnectOptions::default()).await.unwrap();
	let reset_client = Client::new(reset_session.borrowed(), rooms_platform::HostPlatform);
	let reset_directory = Directory::fetch(reset_client.clone()).await.unwrap();
	let reset_events = Rc::new(RefCell::new(Vec::<String>::new()));
	let noted = reset_events.clone();
	let (reset_room, mut reset_messages) = Room::subscribe(
		reset_client,
		reset_directory.open("reset-room").await.unwrap(),
		"alice",
		SubscribeOptions {
			voucher: None,
			on_event: Box::new(move |event| {
				if let rooms_glowcap::client::room::Event::Ended(reason) = event {
					noted.borrow_mut().push(reason.to_string());
				}
			}),
		},
	)
	.await
	.unwrap();
	tokio::time::timeout(Duration::from_secs(5), reset_messages.next())
		.await
		.expect("the reset room roster in time")
		.expect("the reset room stayed open")
		.expect("the reset room roster line");
	let second_runtime = super::runtime().await;
	let second_session = second_runtime.connect(&dial, ConnectOptions::default()).await.unwrap();
	let second_client = Client::new(second_session.borrowed(), rooms_platform::HostPlatform);
	let second_directory = Directory::fetch(second_client.clone()).await.unwrap();
	let second_events = Rc::new(RefCell::new(Vec::<String>::new()));
	let noted = second_events.clone();
	let (second_room, mut second_messages) = Room::subscribe(
		second_client,
		second_directory.enter("reset-room").await.unwrap(),
		"bob",
		SubscribeOptions {
			voucher: None,
			on_event: Box::new(move |event| {
				if let rooms_glowcap::client::room::Event::Ended(reason) = event {
					noted.borrow_mut().push(reason.to_string());
				}
			}),
		},
	)
	.await
	.unwrap();
	tokio::time::timeout(Duration::from_secs(5), second_messages.next())
		.await
		.expect("the second reset room roster in time")
		.expect("the second reset room stayed open")
		.expect("the second reset room roster line");

	// A name on the operator's own connection stays through a reset, as the
	// connection does, and cannot be revoked by row. Every other name goes.
	let op_directory = Directory::fetch(Client::new(session.borrowed(), rooms_platform::HostPlatform))
		.await
		.unwrap();
	let mut op_registration = op_directory.registration();
	op_registration.register("op", &running.location, None).await.unwrap();
	let mut ally_registration = reset_directory.registration();
	ally_registration
		.register("ally", &running.location, None)
		.await
		.unwrap();
	let (_, pages) = whole(&session.send(&op, "operatorSnapshot", &[]).await.unwrap());
	assert_eq!(pages["registrations"].2, 2);
	let own_session = pages["sessions"]
		.1
		.iter()
		.find(|row| boolean(row, 3))
		.map(|row| text(row, 0).to_string())
		.unwrap();
	assert!(
		refused(
			&session,
			&op,
			"revokeNick",
			&[Argument::String("op".into()), Argument::String(own_session)],
		)
		.await
		.contains("this operator's own")
	);
	// The operator's own nickname stays in the inventory and outside the sweep count.
	let batch = cells(
		&session
			.send(
				&op,
				"operatorRetireMatching",
				&[
					Argument::String("registrations".into()),
					Argument::String("op".into()),
					Argument::Integer(4),
				],
			)
			.await
			.unwrap(),
	);
	assert_eq!((int(&batch, 0), int(&batch, 1), text(&batch, 2)), (0, 0, ""));

	// The journal clears on the operator's word, and a reset of everything
	// answers; unknown scopes refuse.
	session.send(&op, "clearOperatorTrouble", &[]).await.unwrap();
	assert!(
		refused(&session, &op, "resetOperatorScope", &[Argument::String("nope".into())])
			.await
			.contains("unknown operator reset scope")
	);
	session
		.send(&op, "resetOperatorScope", &[Argument::String("all".into())])
		.await
		.unwrap();
	tokio::time::timeout(Duration::from_secs(5), async {
		while [&reset_events, &second_events].iter().any(|events| {
			!events
				.borrow()
				.iter()
				.any(|reason| reason.starts_with("room-retired: "))
		}) {
			tokio::time::sleep(Duration::from_millis(10)).await;
		}
	})
	.await
	.expect("factory reset delivered terminal room retirement before session close");
	let (_, pages) = whole(&session.send(&op, "operatorSnapshot", &[]).await.unwrap());
	let (_, registration_rows, registration_total) = &pages["registrations"];
	assert_eq!(
		*registration_total, 1,
		"the operator's own name is the one registration left"
	);
	assert_eq!(text(&registration_rows[0], 0), "op");
	assert!(boolean(&registration_rows[0], 2));
	drop((op_registration, ally_registration));
	let (first_closed, second_closed) = tokio::join!(
		tokio::time::timeout(Duration::from_secs(5), reset_session.closed()),
		tokio::time::timeout(Duration::from_secs(5), second_session.closed()),
	);
	first_closed
		.expect("factory reset closed the first retired room session")
		.ok();
	second_closed
		.expect("factory reset closed the second retired room session")
		.ok();
	drop((reset_room, reset_directory, second_room, second_directory));
	session.close(PendingWork::Cancel).await.unwrap();
	running.stop.send(()).unwrap();
	running.task.await.unwrap().unwrap();
	runtime.close(PendingWork::Cancel).await.unwrap();
	member_runtime.close(PendingWork::Cancel).await.unwrap();
	second_runtime.close(PendingWork::Cancel).await.unwrap();
}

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
	assert_eq!(
		manager_cell(&session.send(&op, "revokeManager", &name).await.unwrap()),
		None
	);
	let first = manager_cell(&session.send(&op, "issueManager", &name).await.unwrap())
		.expect("issuing answers the manager link");
	assert!(first.starts_with("ocapn://"));
	assert_eq!(
		manager_cell(&session.send(&op, "revokeManager", &name).await.unwrap()),
		None
	);
	let second = manager_cell(&session.send(&op, "issueManager", &name).await.unwrap())
		.expect("a second issue answers the manager link");
	assert_ne!(first, second);
	assert!(
		refused(&session, &op, "issueManager", &[Argument::String("nowhere".into())])
			.await
			.contains("no-such-room")
	);
	// Forgetting the room takes its row, its manager link, and its name.
	let manager = session.enliven(&second).await.unwrap();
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
}

/// The manager link cell of a stewardship row: a sturdyref or null.
fn manager_cell(answer: &Argument) -> Option<String> {
	match &cells(answer)[5] {
		Argument::String(link) => Some(link.clone()),
		Argument::Void => None,
		other => panic!("a link or null, not {other:?}"),
	}
}
