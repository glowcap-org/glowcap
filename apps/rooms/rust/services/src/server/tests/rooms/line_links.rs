//! A line's links over real CapTP: said, heard by its poster and by another
//! member, kept through an edit, and read back after a restart.
use super::*;
use rooms_application::room::{
	carries::Carried,
	links::{LineLink, LineLinks},
};

async fn dialed(location: &str) -> (glowcap::Runtime, Client<HostPlatform>) {
	let runtime = runtime().await;
	let dial = glowcap::parse_locator(location).unwrap();
	let session = runtime.connect(&dial, ConnectOptions::default()).await.unwrap();
	(runtime, Client::new(session, HostPlatform))
}

#[tokio::test]
async fn a_linked_line_is_heard_kept_and_read_back_after_a_restart() {
	rooms_testing::local_set::run_within(Duration::from_secs(30), async {
		let temp = Scratch::create("server");
		let running = start(temp.to_path_buf(), tcp()).await;
		let (alice_runtime, alice) = dialed(&running.location).await;
		let (bob_runtime, bob) = dialed(&running.location).await;
		let garden = Directory::fetch(alice.clone()).await.unwrap();
		let garden = garden.open("Garden").await.unwrap();
		let (alice_room, mut alice_lines, _, _) = join(&alice, garden, "Alice").await;
		let entered = Directory::fetch(bob.clone()).await.unwrap();
		let entered = entered.enter("garden").await.unwrap();
		let (bob_room, mut bob_lines, _, _) = join(&bob, entered, "Bob").await;
		assert!(alice_room.carries().is_some_and(|carries| carries.links));

		let links = LineLinks::new([
			LineLink::new("transcript", "ocapn://abc.tcp-testing-only/s/one").unwrap(),
			LineLink::new("terminal", "ocapn://abc.tcp-testing-only/s/two").unwrap(),
		])
		.unwrap();
		let carried = Carried {
			links: links.clone(),
			..Carried::default()
		};
		// A line may be its links alone, and its poster hears it with them.
		let posted = alice_room.say_carrying("", &carried).await.unwrap().unwrap();
		for lines in [&mut alice_lines, &mut bob_lines] {
			let heard = next_said(lines).await;
			assert_eq!((heard.text.as_str(), &heard.links), ("", &links));
			assert!(matches!(heard.marker, Some(marker) if marker.kind == ChangeKind::Said));
		}
		posted.edit("the answer").await.unwrap();
		for lines in [&mut alice_lines, &mut bob_lines] {
			let heard = next_said(lines).await;
			assert_eq!((heard.text.as_str(), &heard.links), ("the answer", &links));
		}
		alice_room.say("plain").await.unwrap();
		assert!(next_said(&mut bob_lines).await.links.is_empty());
		let kept = bob_room.history().await.unwrap();
		assert_eq!(kept.len(), 2);
		assert_eq!((kept[0].text.as_str(), &kept[0].links), ("the answer", &links));
		assert!(kept[1].links.is_empty());

		drop((alice_room, bob_room));
		for client in [&alice, &bob] {
			closing_tolerated(client.session().close(PendingWork::Cancel).await);
		}
		running.stop.send(()).unwrap();
		running.task.await.unwrap().unwrap();
		assert!(running.notices.borrow().is_empty(), "{:?}", running.notices.borrow());
		for runtime in [alice_runtime, bob_runtime] {
			runtime.close(PendingWork::Cancel).await.unwrap();
		}

		let running = start(temp.to_path_buf(), tcp()).await;
		let (runtime, client) = dialed(&running.location).await;
		let directory = Directory::fetch(client.clone()).await.unwrap();
		let garden = directory.open("Garden").await.unwrap();
		let (room, _lines, _, _) = join(&client, garden, "Erin").await;
		let kept = room.history().await.unwrap();
		assert_eq!((kept[0].text.as_str(), &kept[0].links), ("the answer", &links));
		drop((room, directory));
		closing_tolerated(client.session().close(PendingWork::Cancel).await);
		running.stop.send(()).unwrap();
		running.task.await.unwrap().unwrap();
		runtime.close(PendingWork::Cancel).await.unwrap();
	})
	.await;
}
