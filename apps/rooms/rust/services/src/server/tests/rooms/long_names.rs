//! A room with the longest name keeps its lines in a file the file system
//! can hold, and reads them back after a restart.
use super::*;

/// Thirty-two three-byte characters: the most UTF-8 a room name can carry.
fn longest_name() -> String {
	"\u{4e00}".repeat(rooms_application::server::rooms::MAX_ROOM)
}

#[tokio::test]
async fn a_room_with_the_longest_name_keeps_its_lines_across_a_restart() {
	rooms_testing::local_set::run_within(Duration::from_secs(30), async {
		let state = Scratch::create("server-long-name");
		let name = longest_name();
		for first in [true, false] {
			let mut config = super::super::config(
				state.to_path_buf(),
				tcp(),
				Default::default(),
				rooms_application::admission::Settings::defaults(8192, 1),
			);
			config.history = true;
			let running = super::super::start_config(config).await;
			let dial = glowcap::parse_locator(&running.location).unwrap();
			let runtime = runtime().await;
			let client = Client::new(
				runtime.connect(&dial, ConnectOptions::default()).await.unwrap(),
				HostPlatform,
			);
			let directory = Directory::fetch(client.clone()).await.unwrap();
			let entrance = directory.open(&name).await.unwrap();
			let (room, mut lines, _, _) = join(&client, entrance, "Ada").await;
			if first {
				let posted = room.say("a kept line").await.unwrap().unwrap();
				assert_eq!(next_said(&mut lines).await.marker.unwrap().id, posted.id().unwrap());
			} else {
				let kept = room.history().await.unwrap();
				assert_eq!(kept.len(), 1, "the line came back after a restart");
				assert_eq!(kept[0].text, "a kept line");
			}
			drop((lines, room, directory));
			closing_tolerated(client.session().close(PendingWork::Cancel).await);
			running.stop.send(()).unwrap();
			running.task.await.unwrap().unwrap();
			runtime.close(PendingWork::Cancel).await.unwrap();
		}
	})
	.await;
}
