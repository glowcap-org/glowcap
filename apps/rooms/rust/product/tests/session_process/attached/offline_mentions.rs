//! The retained audience remains editable after the room server disconnects.
use super::{attach, host, run, start};
use glowcap::PendingWork;
use rooms_services::session::attached::EffectStatus;
use std::time::{Duration, Instant};

#[test]
fn a_retained_session_can_clear_its_mentions_with_the_room_server_offline() {
	let mut fixture = start("offline-room-mentions");
	let room = fixture.room_id(0);
	run(async {
		let runtime = host().await;
		let view = attach(&runtime, &fixture.peers[0].link).await;
		let before_set = view.revision().await.unwrap();
		let names = [room.clone(), "attached-two".into()];
		assert_eq!(
			view.command("mentions-set", before_set, "setRoomAudience", &names)
				.await
				.unwrap(),
			EffectStatus::Committed
		);
		fixture.server.signal("-TERM");

		// Carry a stale edit through the disconnect to exercise the refusal.
		// Background updates can also move a fresh fence before admission.
		let deadline = Instant::now() + Duration::from_secs(10);
		let mut conflicted_at = None;
		loop {
			let snapshot = view.snapshot().await.unwrap();
			let retained = snapshot.intent.room(&room).expect("the room survives going offline");
			let directory = snapshot
				.intent
				.directories
				.as_slice()
				.iter()
				.find(|row| row.id == retained.directory)
				.expect("the room's directory survives going offline");
			if retained.seat.is_none()
				&& directory.name.is_none()
				&& conflicted_at.is_none_or(|previous| snapshot.revision > previous)
			{
				assert_eq!(retained.audience.names().collect::<Vec<_>>(), ["attached-two"]);
				let base = conflicted_at.map_or(before_set, |_| snapshot.revision);
				let operation = format!("mentions-clear-{base}");
				match view
					.command(&operation, base, "setRoomAudience", std::slice::from_ref(&room))
					.await
					.unwrap()
				{
					EffectStatus::Committed => {
						assert!(conflicted_at.is_some(), "the stale clear committed");
						break;
					}
					EffectStatus::Conflict => conflicted_at = Some(base),
					other => panic!("offline clear at revision {base} returned {other:?}"),
				}
			}
			assert!(
				Instant::now() < deadline,
				"offline audience did not clear after conflict at {conflicted_at:?}"
			);
			tokio::time::sleep(Duration::from_millis(25)).await;
		}
		let snapshot = view.snapshot().await.unwrap();
		assert!(snapshot.intent.room(&room).unwrap().audience.is_empty());
		runtime.close(PendingWork::Cancel).await.unwrap();
	});
	for peer in &mut fixture.peers {
		peer.process.signal("-TERM");
	}
}
