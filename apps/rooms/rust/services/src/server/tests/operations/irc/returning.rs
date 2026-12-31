//! What a member finds when their page reloads: the same proved key on a new
//! connection, with nothing else carried over.
use super::{cap, link, member, peer};
use crate::server::{Asked, tests::*};
use glowcap::{Argument, ConnectOptions, PendingWork, Ref, Session};
use rooms_platform::serving::{TcpProfile, Transport};
use rooms_testing::scratch::Scratch;
use std::time::Duration;

async fn arrive(session: &Session, name: &str) -> Ref {
	let directory = session.fetch("directory").await.unwrap();
	let room = cap(session.send(&directory, "enter", &["net/#a".into()]).await.unwrap());
	let inbox = session.spawn(|_, _| Ok(Argument::Void)).unwrap();
	member(
		session
			.send(&room, "subscribe", &[name.into(), inbox.into()])
			.await
			.unwrap(),
	)
}

async fn submit(session: &Session, seat: &Ref, action: &str, answers: &str) {
	let answer = session
		.send(seat, "submitBridgeForm", &[action.into(), answers.into()])
		.await
		.unwrap();
	assert_eq!(answer, Argument::Void);
}

/// Ask for a nick IRC never answers for, then cancel.
async fn cancelled(irc: &mut peer::Peer, session: &Session, seat: &Ref) {
	let answers = r#"{"nick":"taken"}"#;
	let linking = session.send(seat, "submitBridgeForm", &["link".into(), answers.into()]);
	let cancelling = async {
		irc.attempted.recv().await.unwrap();
		submit(session, seat, "cancel", "{}").await;
	};
	let (linked, ()) = tokio::join!(linking, cancelling);
	assert!(linked.unwrap_err().to_string().contains("cancelled"));
	irc.reject.notify_one();
}

#[tokio::test]
async fn a_reloaded_page_keeps_the_irc_identity_its_member_chose() {
	rooms_testing::local_set::run_within(Duration::from_secs(30), async {
		let mut irc = peer::start().await;
		let temp = Scratch::create("server");
		let transport = Transport::Tcp {
			profile: TcpProfile::Noise,
			bind: "127.0.0.1".into(),
			port: 0,
			announce: None,
		};
		let running = start_with(temp.to_path_buf(), transport, Asked::parse("irc").unwrap()).await;
		let locator = glowcap::parse_locator(&running.location).unwrap();
		let runtime = runtime().await;
		let connect = || runtime.connect(&locator, ConnectOptions::default());

		let session = connect().await.unwrap();
		irc.bridge(&session, &running.capabilities[0].swiss).await;
		// The seat a watcher joins from is let go once the new one is held,
		// which leaves that one in the room.
		let watched = arrive(&session, "").await;
		let seat = arrive(&session, "alice").await;
		session.send(&watched, "leave", &[]).await.unwrap();
		link(&session, &seat, "bob").await;
		let named = [
			"sent once".into(),
			"[]".into(),
			"0123456789abcdef0123456789abcdef".into(),
		];
		session.send(&seat, "postCorrelated", &named).await.unwrap();
		assert_eq!(irc.heard.recv().await.unwrap().1[1], "sent once");
		// A page that closes in good order leaves its rooms first.
		session.send(&seat, "leave", &[]).await.unwrap();
		session.close(PendingWork::Cancel).await.unwrap();

		let session = connect().await.unwrap();
		let seat = arrive(&session, "alice").await;
		// A page that lost the answer asks again, and the channel hears nothing.
		session.send(&seat, "postCorrelated", &named).await.unwrap();
		session.send(&seat, "post", &["back again".into()]).await.unwrap();
		let (nick, heard) = irc.heard.recv().await.unwrap();
		assert_eq!((nick.as_str(), heard[1].as_str()), ("bob", "back again"));
		// Cancelling a link still being made puts back the one it replaced.
		cancelled(&mut irc, &session, &seat).await;
		session.send(&seat, "post", &["still bob".into()]).await.unwrap();
		assert_eq!(irc.heard.recv().await.unwrap().0, "bob");
		submit(&session, &seat, "disconnect", "{}").await;
		// With nothing to put back, it leaves the member off IRC.
		cancelled(&mut irc, &session, &seat).await;
		session.close(PendingWork::Cancel).await.unwrap();

		let session = connect().await.unwrap();
		let seat = arrive(&session, "alice").await;
		let refused = session.send(&seat, "post", &["not to IRC".into()]).await.unwrap_err();
		assert!(refused.to_string().contains("Rooms only"), "{refused}");
		session.close(PendingWork::Cancel).await.unwrap();

		// The link a returning page begins can be cancelled too, and then the
		// member's next page begins none.
		let runtime = self::runtime().await;
		let session = runtime.connect(&locator, ConnectOptions::default()).await.unwrap();
		link(&session, &arrive(&session, "ghost").await, "ghost").await;
		session.close(PendingWork::Cancel).await.unwrap();
		for begins in [true, false] {
			let session = runtime.connect(&locator, ConnectOptions::default()).await.unwrap();
			let seat = arrive(&session, "ghost").await;
			if begins {
				irc.attempted.recv().await.unwrap();
				submit(&session, &seat, "cancel", "{}").await;
				irc.reject.notify_one();
			}
			let refused = session.send(&seat, "post", &["not to IRC".into()]).await.unwrap_err();
			assert!(refused.to_string().contains("Rooms only"), "{refused}");
			session.close(PendingWork::Cancel).await.unwrap();
		}
		runtime.close(PendingWork::Cancel).await.unwrap();

		running.stop.send(()).unwrap();
		running.task.await.unwrap().unwrap();
		runtime.close(PendingWork::Cancel).await.unwrap();
		irc.stop().await;
	})
	.await;
}
