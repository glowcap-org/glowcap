//! A registered room's line numbers survive a restart without a history writer.
use super::*;

#[tokio::test]
async fn a_registered_room_numbers_on_across_a_restart_with_history_off() {
	rooms_testing::local_set::run_within(Duration::from_secs(30), async {
		let state = Scratch::create("server-line-numbers");
		let key = RecoveryKey::from_entropy([9; 16]);
		let mut last = 0;
		for first in [true, false] {
			let mut config = super::super::config(
				state.to_path_buf(),
				tcp(),
				Default::default(),
				rooms_application::admission::Settings::defaults(8192, 1),
			);
			config.history = false;
			let running = super::super::start_config(config).await;
			let dial = glowcap::parse_locator(&running.location).unwrap();
			let runtime = runtime().await;
			let client = Client::new(
				runtime.connect(&dial, ConnectOptions::default()).await.unwrap(),
				HostPlatform,
			);
			let directory = Directory::fetch(client.clone()).await.unwrap();
			let entrance = if first {
				directory
					.open_managed("Garden", RoomPolicy::Open, &key)
					.await
					.unwrap()
					.room
			} else {
				directory.enter("Garden").await.unwrap()
			};
			let (room, mut lines, _, _) = join(&client, entrance, "Ada").await;
			assert!(room.history().await.is_err());
			let posted = room.say("a numbered post").await.unwrap().unwrap();
			let id = posted.id().unwrap();
			assert_eq!(next_said(&mut lines).await.marker.unwrap().id, id);
			assert!(id.get() > last);
			last = id.get();
			drop((lines, room, directory));
			closing_tolerated(client.session().close(PendingWork::Cancel).await);
			running.stop.send(()).unwrap();
			running.task.await.unwrap().unwrap();
			runtime.close(PendingWork::Cancel).await.unwrap();
		}
		assert!(state.join("history/line-numbers").is_file());
		let room_file = rooms_application::server::history::file_name(key.as_str());
		assert!(!state.join("history").join(room_file).exists());
	})
	.await;
}
