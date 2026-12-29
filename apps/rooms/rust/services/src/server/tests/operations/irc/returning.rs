//! What a member finds when their page reloads: the same proved key on a new
//! connection, with nothing else carried over.
use super::{cap, member, peer};
use crate::server::{Asked, tests::*};
use glowcap::{Argument, ConnectOptions, PendingWork, Ref, Session};
use rooms_platform::serving::{TcpProfile, Transport};
use rooms_testing::scratch::Scratch;
use std::time::Duration;

async fn arrive(session: &Session) -> Ref {
	let directory = session.fetch("directory").await.unwrap();
	let room = cap(session.send(&directory, "enter", &["net/#a".into()]).await.unwrap());
	let inbox = session.spawn(|_, _| Ok(Argument::Void)).unwrap();
	member(
		session
			.send(&room, "subscribe", &["alice".into(), inbox.into()])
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
		let gateway = session.fetch(&running.capabilities[0].swiss).await.unwrap();
		let choice = serde_json::json!({
			"name": "net", "host": "127.0.0.1", "port": irc.port.to_string(),
			"nick": "feed", "realname": "Rooms bridge bot; admin: fixture-admin", "tls": "off"
		});
		session
			.send(&gateway, "openConnection", &[choice.to_string().into()])
			.await
			.unwrap();
		let network = cap(session.send(&gateway, "connection", &["net".into()]).await.unwrap());
		session
			.send(&network, "addLease", &[r#"{"channel":"a","permission":"on"}"#.into()])
			.await
			.unwrap();
		let seat = arrive(&session).await;
		submit(&session, &seat, "link", r#"{"nick":"bob"}"#).await;
		let named = [
			"sent once".into(),
			"[]".into(),
			"0123456789abcdef0123456789abcdef".into(),
		];
		session.send(&seat, "postCorrelated", &named).await.unwrap();
		assert_eq!(irc.heard.recv().await.unwrap().1[1], "sent once");
		session.close(PendingWork::Cancel).await.unwrap();

		let session = connect().await.unwrap();
		let seat = arrive(&session).await;
		// A page that lost the answer asks again, and the channel hears nothing.
		session.send(&seat, "postCorrelated", &named).await.unwrap();
		session.send(&seat, "post", &["back again".into()]).await.unwrap();
		let (nick, heard) = irc.heard.recv().await.unwrap();
		assert_eq!((nick.as_str(), heard[1].as_str()), ("bob", "back again"));
		submit(&session, &seat, "disconnect", "{}").await;
		session.close(PendingWork::Cancel).await.unwrap();

		let session = connect().await.unwrap();
		let seat = arrive(&session).await;
		let refused = session.send(&seat, "post", &["not to IRC".into()]).await.unwrap_err();
		assert!(refused.to_string().contains("Rooms only"), "{refused}");
		session.close(PendingWork::Cancel).await.unwrap();

		running.stop.send(()).unwrap();
		running.task.await.unwrap().unwrap();
		runtime.close(PendingWork::Cancel).await.unwrap();
		irc.stop().await;
	})
	.await;
}
