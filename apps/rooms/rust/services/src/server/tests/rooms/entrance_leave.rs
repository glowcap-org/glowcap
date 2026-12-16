//! A connection gives up the seat it holds in a room by calling `leave` on
//! the room's entrance, as a join that landed unseen left it no seat
//! reference. The leave names its join's token and ends that join's seat
//! alone. It is told when the connection holds no seat under that token, and
//! it is cleanup, so ingress limits never refuse it.
use super::*;

/// Alice and Bob sit in one room and Carol holds only its entrance. Bob
/// spends every incoming request his peer may make, then leaves through the
/// entrance. Alice's seat stays.
#[tokio::test]
async fn an_entrance_leave_ends_only_the_callers_seat_past_ingress_limits() {
	rooms_testing::local_set::run_within(Duration::from_secs(20), async {
		let temp = Scratch::create("server");
		let settings = rooms_application::admission::Settings::parse(
			|key| (key == "admission-rates").then(|| "ingress=24/24".into()),
			8192,
			1,
		)
		.unwrap();
		let running =
			super::super::start_with_admission(temp.to_path_buf(), tcp(), crate::server::Asked::default(), settings)
				.await;
		let locator = glowcap::parse_locator(&running.location).unwrap();
		let mut runtimes = Vec::new();
		let mut clients = Vec::new();
		for _ in 0..3 {
			let runtime = runtime().await;
			clients.push(Client::new(
				runtime.connect(&locator, ConnectOptions::default()).await.unwrap(),
				HostPlatform,
			));
			runtimes.push(runtime);
		}
		let [alice, bob, carol] = [&clients[0], &clients[1], &clients[2]];
		let opened = Directory::fetch(alice.clone())
			.await
			.unwrap()
			.open("Porch")
			.await
			.unwrap();
		let (alice_room, _alice_lines) = Room::subscribe(alice.clone(), opened, "Alice", SubscribeOptions::default())
			.await
			.unwrap();
		let entered = Directory::fetch(bob.clone())
			.await
			.unwrap()
			.enter("Porch")
			.await
			.unwrap();
		let (bob_room, _bob_lines) = Room::subscribe(bob.clone(), entered.clone(), "Bob", SubscribeOptions::default())
			.await
			.unwrap();
		let stranger = Directory::fetch(carol.clone())
			.await
			.unwrap()
			.enter("Porch")
			.await
			.unwrap();
		let refused = carol
			.session()
			.send(&stranger, "leave", &["join-1".into()])
			.await
			.unwrap_err();
		assert_eq!(
			binding_failure(&refused).map(|failure| failure.code),
			Some(FailureCode::NotRoomMember),
			"a connection with no seat is told so: {refused}"
		);
		// A leave that names another join's token is not this seat's.
		let stale = bob
			.session()
			.send(&entered, "leave", &["join-0".into()])
			.await
			.unwrap_err();
		assert_eq!(
			binding_failure(&stale).map(|failure| failure.code),
			Some(FailureCode::NotRoomMember),
			"a leave under another join's token keeps the seat: {stale}"
		);
		alice_room.say("still here").await.unwrap();
		bob_room.say("still here").await.unwrap();
		// Bob spends his ingress allowance on reads of the entrance.
		let mut limited = false;
		for _ in 0..64 {
			if let Err(error) = bob.session().send(&entered, "called", &[]).await {
				assert_eq!(
					binding_failure(&error).map(|failure| failure.code),
					Some(FailureCode::RateLimited),
					"{error}"
				);
				limited = true;
				break;
			}
		}
		assert!(limited, "the ingress limit never refused a read");
		// The client names a connection's first join `join-1`.
		bob.session().send(&entered, "leave", &["join-1".into()]).await.unwrap();
		// The second leave meets no seat, so the first one ended it.
		let again = bob
			.session()
			.send(&entered, "leave", &["join-1".into()])
			.await
			.unwrap_err();
		assert_eq!(
			binding_failure(&again).map(|failure| failure.code),
			Some(FailureCode::NotRoomMember),
			"the seat is left once: {again}"
		);
		alice_room.say("the other seat stays").await.unwrap();
		drop(bob_room);
		alice_room.leave().await.unwrap();
		for client in &clients {
			closing_tolerated(client.session().close(PendingWork::Cancel).await);
		}
		running.stop.send(()).unwrap();
		running.task.await.unwrap().unwrap();
		for runtime in runtimes {
			runtime.close(PendingWork::Cancel).await.unwrap();
		}
	})
	.await;
}
