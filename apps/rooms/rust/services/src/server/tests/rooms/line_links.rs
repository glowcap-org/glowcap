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

#[tokio::test]
async fn a_standing_thread_link_can_be_read_without_its_opening_line() {
	use rooms_application::room::{
		place::Place,
		threads::{PUBLICATIONS, PUBLISH, PublicationKey},
	};
	rooms_testing::local_set::run_within(Duration::from_secs(45), async {
		let temp = Scratch::create("standing-thread");
		let admission = rooms_application::admission::Settings::parse(
			|key| (key == "admission-scale").then(|| "100".into()),
			8192,
			1,
		)
		.unwrap();
		let running =
			super::super::start_with_admission(temp.to_path_buf(), tcp(), crate::server::Asked::default(), admission)
				.await;
		let (owner_runtime, owner) = dialed(&running.location).await;
		let owner_dir = Directory::fetch(owner.clone()).await.unwrap();
		let (owner_room, mut owner_lines, _, _) = join(&owner, owner_dir.open("Garden").await.unwrap(), "Owner").await;
		let key = PublicationKey::from_bytes([7; PublicationKey::BYTES]);
		let place = Place::Opens(key.word());
		let _line = owner_room
			.say_carrying(
				"Open the agent session",
				&Carried {
					place,
					..Carried::default()
				},
			)
			.await
			.unwrap()
			.unwrap();
		next_said(&mut owner_lines).await;
		let watch = "ocapn://abc.tcp-testing-only/s/thread-watch";
		let owner_seat = raw_seat(&owner, owner_room.reference(), "Owner").await;
		let (first, first_called) = lifetime(&owner);
		owner
			.session()
			.send(
				&owner_seat,
				PUBLISH,
				&[key.encode().into(), "thread".into(), watch.into(), first.clone().into()],
			)
			.await
			.unwrap();
		let mut first_answer = first_called.await.unwrap();
		owner
			.session()
			.send(
				&owner_seat,
				PUBLISH,
				&[key.encode().into(), "thread".into(), watch.into(), first.into()],
			)
			.await
			.unwrap();

		for index in 0..2_000 {
			let text = format!("room history after the opening line {index}");
			let arguments = [text.into()];
			loop {
				match owner.session().send(&owner_seat, "post", &arguments).await {
					Ok(_) => break,
					Err(error) => {
						let delay = binding_failure(&error)
							.and_then(|failure| {
								if failure.code == FailureCode::AdmissionBusy
									&& failure.detail == "the history writer queue is full"
								{
									Some(1)
								} else {
									failure.retry_advice().map(|advice| advice.retry_ms)
								}
							})
							.unwrap_or_else(|| panic!("posting history line {index}: {error}"));
						tokio::time::sleep(Duration::from_millis(delay)).await;
					}
				}
			}
		}

		let (reader_runtime, reader) = dialed(&running.location).await;
		let reader_dir = Directory::fetch(reader.clone()).await.unwrap();
		let (reader_room, _reader_lines, _, _) =
			join(&reader, reader_dir.enter("Garden").await.unwrap(), "Reader").await;
		let history = reader_room.history().await.unwrap();
		assert!(!history.is_empty());
		assert!(
			history
				.iter()
				.all(|line| line.text.starts_with("room history after the opening line"))
		);
		let reader_seat = raw_seat(&reader, reader_room.reference(), "Reader").await;
		let read = || async { reader.session().send(&reader_seat, PUBLICATIONS, &[]).await.unwrap() };
		let publications = read().await;
		let [publication] = publications.as_list().unwrap() else {
			panic!("one standing link")
		};
		let fields = publication.as_list().unwrap();
		assert_eq!(fields[0].as_str(), Some(key.word().to_string().as_str()));
		assert_eq!(fields[2].as_str(), Some("Owner"));
		assert_eq!(fields[3].as_str(), Some("thread"));
		assert_eq!(fields[4].as_str(), Some(watch));
		let (other, _) = lifetime(&reader);
		assert!(
			reader
				.session()
				.send(
					&reader_seat,
					PUBLISH,
					&[key.encode().into(), "thread".into(), watch.into(), other.into()]
				)
				.await
				.is_err()
		);

		// The old remote answer may still complete after the room has
		// replaced the standing link on the same seat.
		let successor = "ocapn://abc.tcp-testing-only/s/successor";
		let (second, second_called) = lifetime(&owner);
		owner
			.session()
			.send(
				&owner_seat,
				PUBLISH,
				&[key.encode().into(), "thread".into(), successor.into(), second.into()],
			)
			.await
			.unwrap();
		let mut second_answer = second_called.await.unwrap();
		first_answer.fulfill(&glowcap::Argument::Void).unwrap();
		assert_eq!(read().await.as_list().unwrap().len(), 1);

		let first_author = fields[1].as_str().unwrap();
		owner.session().send(&owner_seat, "leave", &[]).await.unwrap();
		assert!(read().await.as_list().unwrap().is_empty());
		let replacement_seat = raw_seat(&owner, owner_room.reference(), "Owner").await;
		let (rebound, rebound_called) = lifetime(&owner);
		owner
			.session()
			.send(
				&replacement_seat,
				PUBLISH,
				&[key.encode().into(), "thread".into(), successor.into(), rebound.into()],
			)
			.await
			.unwrap();
		let publications = read().await;
		let [publication] = publications.as_list().unwrap() else {
			panic!("one rebound link")
		};
		let fields = publication.as_list().unwrap();
		assert_ne!(fields[1].as_str(), Some(first_author));
		assert_eq!(fields[4].as_str(), Some(successor));
		let mut rebound_answer = rebound_called.await.unwrap();
		second_answer.break_with("old seat ended").unwrap();
		assert_eq!(read().await.as_list().unwrap().len(), 1);
		rebound_answer.break_with("current object closed").unwrap();
		while !read().await.as_list().unwrap().is_empty() {
			tokio::task::yield_now().await;
		}

		for client in [&owner, &reader] {
			closing_tolerated(client.session().close(PendingWork::Cancel).await);
		}
		running.stop.send(()).unwrap();
		running.task.await.unwrap().unwrap();
		for runtime in [owner_runtime, reader_runtime] {
			runtime.close(PendingWork::Cancel).await.unwrap();
		}

		let admission = rooms_application::admission::Settings::parse(
			|option| (option == "admission-rates").then(|| "room-transient=1/1".into()),
			8192,
			1,
		)
		.unwrap();
		let restarted =
			super::super::start_with_admission(temp.to_path_buf(), tcp(), crate::server::Asked::default(), admission)
				.await;
		let (runtime, resumed) = dialed(&restarted.location).await;
		let directory = Directory::fetch(resumed.clone()).await.unwrap();
		let entrance = directory.open("Garden").await.unwrap();
		let seat = raw_seat(&resumed, &entrance, "Owner").await;
		let (current_lifetime, called) = lifetime(&resumed);
		let current = resumed.session().send(&seat, PUBLICATIONS, &[]).await.unwrap();
		assert!(current.as_list().unwrap().is_empty());
		resumed
			.session()
			.send(
				&seat,
				PUBLISH,
				&[
					key.encode().into(),
					"thread".into(),
					watch.into(),
					current_lifetime.clone().into(),
				],
			)
			.await
			.unwrap();
		let current = resumed.session().send(&seat, PUBLICATIONS, &[]).await.unwrap();
		assert_eq!(current.as_list().unwrap().len(), 1);
		let error = resumed
			.session()
			.send(
				&seat,
				PUBLISH,
				&[
					key.encode().into(),
					"thread".into(),
					watch.into(),
					current_lifetime.into(),
				],
			)
			.await
			.unwrap_err();
		let advice = binding_failure(&error).unwrap().retry_advice().unwrap();
		assert_eq!(advice.class, rooms_application::admission::Class::RoomTransient);
		assert!(
			resumed
				.session()
				.send(&seat, PUBLISH, &[key.encode().into()])
				.await
				.is_err()
		);
		called.await.unwrap().fulfill(&glowcap::Argument::Void).unwrap();
		while !resumed
			.session()
			.send(&seat, PUBLICATIONS, &[])
			.await
			.unwrap()
			.as_list()
			.unwrap()
			.is_empty()
		{
			tokio::task::yield_now().await;
		}

		closing_tolerated(resumed.session().close(PendingWork::Cancel).await);
		restarted.stop.send(()).unwrap();
		restarted.task.await.unwrap().unwrap();
		runtime.close(PendingWork::Cancel).await.unwrap();
	})
	.await;
}

async fn raw_seat(client: &Client<HostPlatform>, entrance: &glowcap::Ref, nick: &str) -> glowcap::Ref {
	let inbox = client
		.session()
		.spawn_owned(|_, _| Ok(glowcap::Argument::Void))
		.unwrap();
	let result = client
		.session()
		.send(
			entrance,
			rooms_application::room::membership::SUBSCRIBE,
			&[nick.into(), inbox.into(), "join".into()],
		)
		.await
		.unwrap();
	glowcap::Ref::try_from(&result.as_list().unwrap()[0]).unwrap()
}

/// A publisher holds the answer to the one lifetime call admitted for this object.
fn lifetime(client: &Client<HostPlatform>) -> (glowcap::Ref, tokio::sync::oneshot::Receiver<glowcap::Resolver>) {
	let host = client.session().host();
	let (send, called) = tokio::sync::oneshot::channel();
	let mut send = Some(send);
	let reference = client
		.session()
		.spawn_owned(move |verb, args| {
			assert_eq!(verb, Some(rooms_application::room::threads::LIFETIME_ENDED));
			assert!(args.is_empty());
			assert!(send.take().unwrap().send(host.defer_turn().unwrap()).is_ok());
			Ok(glowcap::Argument::Void)
		})
		.unwrap();
	(reference, called)
}
