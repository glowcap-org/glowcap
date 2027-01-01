//! Hold the actual authority writer between preparation and disk I/O.
//! Names must exclude competing publication during the wait and uncertainty.
use super::*;
use glowcap::Argument;
use rooms_application::{
	room::policy::RoomPolicy,
	server::{links::Registration, rooms::RoomKey},
};
use std::time::Duration;

#[test]
fn pending_room_names_survive_the_write_wait_and_uncertain_replacement() {
	let runtime = tokio::runtime::Builder::new_current_thread()
		.enable_all()
		.max_blocking_threads(1)
		.build()
		.unwrap();
	runtime.block_on(rooms_testing::local_set::run_within(
		Duration::from_secs(30),
		scenario(),
	));
}

const ID: &str = "~1234567890abcdef1234567890abcdef";

async fn scenario() {
	let temp = rooms_testing::scratch::Scratch::create("pending-names");
	let config = Config::parse(
		[format!("--state={}", temp.display()), "--transport=tcp".into()],
		|_| None,
	)
	.unwrap()
	.unwrap();
	let mut peer = Peer::open(config, Rc::new(|_| {})).await.unwrap();
	let shared = peer.state.clone();
	let writer = peer.owners.authority.take().unwrap();
	let writing = tokio::task::spawn_local(writer.run(shared.clone()));
	let created = authority::queue::request(
		&shared.borrow(),
		"roomAuthorities",
		|state| {
			Ok(state.authority.remembered(
				ID,
				false,
				true,
				Some(Registration {
					name: "original",
					policy: RoomPolicy::Open,
				}),
			)?)
		},
		|_| Ok(Argument::Void),
	);
	created.await.unwrap();

	// Occupy the only blocking worker. Its sender is dropped on panic too,
	// so the test runtime can always shut down without a stranded worker.
	let (release, held) = std::sync::mpsc::channel::<()>();
	let (entered, ready) = tokio::sync::oneshot::channel();
	let blocking = tokio::task::spawn_blocking(move || {
		entered.send(()).unwrap();
		let _ = held.recv();
	});
	ready.await.unwrap();
	let (prepared, pending) = tokio::sync::oneshot::channel();
	let renamed = authority::queue::request(
		&shared.borrow(),
		"setRoomPolicy",
		move |state| {
			prepared.send(()).unwrap();
			Ok(state
				.authority
				.with_managed_room_policy(ID, "net/#renamed", RoomPolicy::Open)?)
		},
		|_| Ok(Argument::Void),
	);
	let renamed = tokio::task::spawn_local(renamed);
	pending.await.unwrap();
	{
		let state = shared.borrow();
		assert_eq!(state.authority.managed_room(ID).unwrap().name, "original");
		assert!(state.public_name_taken("ORIGINAL", None));
		assert!(state.public_name_taken("NET/#RENAMED", None));
		assert!(!state.public_name_taken(ID, None));
		assert!(
			!state.authority_writer.claims_name("original", None),
			"a recorded name needs no claim"
		);
		let own = RoomKey::managed(ID);
		assert!(!state.public_name_taken("net/#renamed", Some(&own)));
	}
	release.send(()).unwrap();
	blocking.await.unwrap();
	renamed.await.unwrap().unwrap();
	assert!(!shared.borrow().public_name_taken("original", None));
	assert!(shared.borrow().public_name_taken("net/#renamed", None));
	assert!(!shared.borrow().authority_writer.claims_name("net/#renamed", None));

	let file = temp.join(rooms_application::server::document::FILE);
	let saved = temp.join("rooms.saved");
	std::fs::rename(&file, &saved).unwrap();
	std::fs::create_dir(&file).unwrap();
	let uncertain = authority::queue::request(
		&shared.borrow(),
		"setRoomPolicy",
		|state| {
			Ok(state
				.authority
				.with_managed_room_policy(ID, "uncertain", RoomPolicy::Open)?)
		},
		|_| Ok(Argument::Void),
	);
	assert!(uncertain.await.unwrap_err().contains("write is uncertain"));
	assert!(shared.borrow().public_name_taken("uncertain", None));
	assert!(shared.borrow().public_name_taken("net/#renamed", None));
	let refused = authority::queue::request(
		&shared.borrow(),
		"roomAuthorities",
		|_| panic!("stale preparation ran"),
		|_| Ok(Argument::Void),
	);
	assert!(refused.await.unwrap_err().contains("requires restart reconciliation"));
	assert!(shared.borrow().public_name_taken("uncertain", None));
	std::fs::remove_dir(&file).unwrap();
	std::fs::rename(&saved, &file).unwrap();
	shared.borrow().authority_writer.stop();
	writing.await.unwrap();
	drop(shared);
	peer.close().await.unwrap();
}
