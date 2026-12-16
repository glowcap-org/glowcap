//! A post sent again under its operation name makes no second line: the room
//! answers with the first line's number and tells only the sender again.
use super::*;
use glowcap::Argument;
use rooms_application::{open_graph::Selection, room::correlation};

#[tokio::test]
async fn a_post_sent_again_under_its_name_is_answered_with_the_first_line() {
	rooms_testing::local_set::run_within(Duration::from_secs(30), async {
		let state = Scratch::create("server-named-posts");
		let running = start(state.to_path_buf(), tcp()).await;
		let dial = glowcap::parse_locator(&running.location).unwrap();
		let (runtime, elsewhere) = (runtime().await, runtime().await);
		let client = Client::new(
			runtime.connect(&dial, ConnectOptions::default()).await.unwrap(),
			HostPlatform,
		);
		let directory = Directory::fetch(client.clone()).await.unwrap();
		let garden = directory.open("Garden").await.unwrap();
		// A connection holds one seat in a room, so Bob has his own. Each
		// member counts what the room tells it.
		let other = Client::new(
			elsewhere.connect(&dial, ConnectOptions::default()).await.unwrap(),
			HostPlatform,
		);
		let entered = Directory::fetch(other.clone())
			.await
			.unwrap()
			.enter("Garden")
			.await
			.unwrap();
		let seat = async |client: &Client<HostPlatform>, room: &glowcap::Ref, nick: &str| {
			let told = Rc::new(RefCell::new(0usize));
			let counted = told.clone();
			let inbox = client
				.session()
				.spawn_owned(move |_, _| {
					*counted.borrow_mut() += 1;
					Ok(Argument::Void)
				})
				.unwrap();
			let subscribed = client
				.session()
				.send(room, "subscribe", &[nick.into(), inbox.into()])
				.await
				.unwrap();
			let Argument::Reference(seat) = &subscribed.as_list().unwrap()[0] else {
				panic!("membership capability")
			};
			(seat.clone(), told)
		};
		let (alice, alice_told) = seat(&client, &garden, "Alice").await;
		let (_bob, bob_told) = seat(&other, &entered, "Bob").await;
		let post = async |text: &str, operation: &str| {
			let args = [text.into(), Selection::default().encode().into(), operation.into()];
			let answer = client.session().send(&alice, correlation::POST, &args).await.unwrap();
			let answer = answer.as_list().unwrap();
			let Argument::Reference(line) = &answer[1] else {
				panic!("line capability")
			};
			(answer[0].as_i64().unwrap(), line.clone())
		};
		let (alice_before, bob_before) = (*alice_told.borrow(), *bob_told.borrow());
		let (first, _) = post("hello", "send-1").await;
		assert_eq!(*alice_told.borrow(), alice_before + 1);
		assert_eq!(*bob_told.borrow(), bob_before + 1);
		// The answer to the first post was lost, so the same post is sent again.
		let (again, line) = post("hello", "send-1").await;
		assert_eq!(again, first);
		assert_eq!(
			*alice_told.borrow(),
			alice_before + 2,
			"the sender is told its line again"
		);
		assert_eq!(*bob_told.borrow(), bob_before + 1, "nobody else hears a second line");
		// Other words under the name are refused, and nobody hears a line.
		let args = ["goodbye".into(), Selection::default().encode().into(), "send-1".into()];
		let refused = client.session().send(&alice, correlation::POST, &args).await;
		let refused = refused.expect_err("other words under a held name").to_string();
		assert!(
			refused.contains("already named a message with other words"),
			"{refused}"
		);
		assert_eq!(*bob_told.borrow(), bob_before + 1);
		// Another name is another line.
		let (second, _) = post("hello", "send-2").await;
		assert_ne!(second, first);
		assert_eq!(*bob_told.borrow(), bob_before + 2);
		// The capability a repeat answers with is the line's own. Once the line
		// is taken back, its name is free and a post under it is a new line.
		client
			.session()
			.send(&line, rooms_application::protocol_data::WITHDRAW, &[])
			.await
			.unwrap();
		let (fresh, _) = post("hello", "send-1").await;
		assert!(fresh != first && fresh != second);
		closing_tolerated(other.session().close(PendingWork::Cancel).await);
		closing_tolerated(client.session().close(PendingWork::Cancel).await);
		running.stop.send(()).unwrap();
		running.task.await.unwrap().unwrap();
		runtime.close(PendingWork::Cancel).await.unwrap();
		elsewhere.close(PendingWork::Cancel).await.unwrap();
	})
	.await;
}
